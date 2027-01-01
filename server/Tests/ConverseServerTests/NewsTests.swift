import Foundation
import NIOCore
import Vapor
import XCTest
@testable import ConverseServer

/// News from the agent: opt-in, relay, acknowledgement, history and details (CVS-152).
final class NewsTests: XCTestCase {
    /// Discovers the extension and yields the items fed to it. Records `news` calls, acks (with the
    /// history size each ack saw) and chat requests.
    private final class NewsAgent: Agent, @unchecked Sendable {
        private let lock = NSLock()
        private var calls = 0, replies = 0, sent = 0
        private var acked: [(id: String, historyCount: Int)] = []
        private let items: AsyncStream<NewsItem>
        private let feed: AsyncStream<NewsItem>.Continuation
        var history: HistoryStore?

        init() { (items, feed) = AsyncStream<NewsItem>.makeStream() }

        private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }
        var newsCalls: Int { locked { calls } }
        var replyCount: Int { locked { replies } }
        var delivered: Int { locked { sent } }
        var acks: [(id: String, historyCount: Int)] { locked { acked } }

        func add(_ id: String, _ headline: String = "Backup finished", result: String = "", urgent: Bool = false) {
            feed.yield(NewsItem(id: id, headline: headline, result: result, urgent: urgent))
        }

        func reply(to history: [ChatMessage]) async throws -> String {
            locked { replies += 1 }
            return "Sure thing."
        }
        func discover() async -> Bool { true }
        func news(onItem: @escaping @Sendable (NewsItem) async -> Void) async {
            locked { calls += 1 }
            for await item in items {
                await onItem(item)
                locked { sent += 1 }
            }
        }
        func acknowledge(news id: String) async {
            let count = (try? history?.load(phone: testPhone).count) ?? -1
            locked { acked.append((id, count)) }
        }
    }

    private static let ready = #"{"type":"news.ready"}"#
    private static func heard(_ id: String) -> String { #"{"type":"news.heard","id":"\#(id)"}"# }
    private static func details(_ id: String) -> String { #"{"type":"news.details","id":"\#(id)"}"# }

    func testAppThatNeverOptsInSeesNoChange() async throws {
        let agent = NewsAgent()
        agent.add("job-42")
        try await withServer(agent) { wire, store in
            try await wire.send(#"{"type":"user.text","text":"hi"}"#)
            let frames = try await Self.untilDone(wire)
            XCTAssertEqual(frames.map { $0["type"] as? String }, ["agent.sentence", "agent.audio", "agent.done"])
            try await wire.heard(1)
            let stored = try await history(store, reaching: 2)
            XCTAssertEqual(stored, [.init(role: .user, content: "hi"), .init(role: .assistant, content: "Sure thing.")])
            XCTAssertEqual(agent.newsCalls, 0)
        }
    }

    func testOptInRelaysItemsWithoutTheirResult() async throws {
        let agent = NewsAgent()
        try await withServer(agent) { wire, _ in
            try await wire.send(Self.ready)
            try await wire.send(Self.ready)  // A repeat is ignored.
            agent.add("job-42", result: "All 3 volumes copied.", urgent: true)
            let frame = try await wire.next()
            XCTAssertEqual(frame as NSDictionary, [
                "type": "news.item", "id": "job-42", "headline": "Backup finished", "source": "agent", "urgent": true,
            ])
            XCTAssertEqual(agent.newsCalls, 1)
        }
    }

    func testHeardStoresTheHeadlineThenAcknowledges() async throws {
        let agent = NewsAgent()
        try await withServer(agent) { wire, store in
            try await wire.send(Self.ready)
            agent.add("job-42")
            _ = try await wire.next()
            try await wire.send(Self.heard("job-42"))
            let stored = try await history(store, reaching: 1)
            XCTAssertEqual(stored, [.init(role: .assistant, content: "Backup finished")])
            try await Self.waitUntil { !agent.acks.isEmpty }
            XCTAssertEqual(agent.acks.map(\.id), ["job-42"])
            XCTAssertEqual(agent.acks.first?.historyCount, 1, "Acknowledged after the file was written")
            // Back to idle: a normal turn follows.
            try await wire.send(#"{"type":"user.text","text":"hi"}"#)
            let turnFrames = try await Self.untilDone(wire)
            XCTAssertEqual(turnFrames.count, 3)
            // Heard twice is not pending any more.
            try await wire.heard(1)
            _ = try await history(store, reaching: 3)
            try await wire.send(Self.heard("job-42"))
            while (try? await wire.next()) != nil {}
            XCTAssertEqual(wire.closeCode, .policyViolation)
        }
    }

    func testSeveralHeardInARowAreAllStoredInOrder() async throws {
        let agent = NewsAgent()
        try await withServer(agent) { wire, store in
            try await wire.send(Self.ready)
            for (id, headline) in [("a", "First done"), ("b", "Second done"), ("c", "Third done")] {
                agent.add(id, headline)
                _ = try await wire.next()
            }
            // A grouped announcement: every heard goes out at once, without waiting for storage.
            for id in ["a", "b", "c"] { try await wire.send(Self.heard(id)) }
            let stored = try await history(store, reaching: 3)
            XCTAssertEqual(stored.map(\.content), ["First done", "Second done", "Third done"])
            try await Self.waitUntil { agent.acks.count == 3 }
            XCTAssertEqual(Set(agent.acks.map(\.id)), ["a", "b", "c"])
            try await wire.send(#"{"type":"user.text","text":"hi"}"#)
            let turnFrames = try await Self.untilDone(wire)
            XCTAssertEqual(turnFrames.count, 3)
            try await wire.heard(1)
            _ = try await history(store, reaching: 5)
        }
    }

    func testHeardWithFullHistoryStoresNothingAndStillAcknowledges() async throws {
        let agent = NewsAgent()
        let store = try temporaryHistory(maxBytes: 100)
        try store.append(phone: testPhone, user: String(repeating: "x", count: 90), reply: "ok")
        try await withServer(agent, history: store) { wire, store in
            try await wire.send(Self.ready)
            agent.add("job-42")
            _ = try await wire.next()
            try await wire.send(Self.heard("job-42"))
            let full = try await wire.next()
            XCTAssertEqual(full["type"] as? String, "history.full")
            while (try? await wire.next()) != nil {}
            XCTAssertEqual(wire.closeCode, .normalClosure)
            XCTAssertEqual(try store.load(phone: testPhone).count, 2)
            try await Self.waitUntil { !agent.acks.isEmpty }
            XCTAssertEqual(agent.acks.map(\.id), ["job-42"])
        }
    }

    func testDetailsSpeakTheResultWithoutTheAgent() async throws {
        let agent = NewsAgent()
        try await withServer(agent) { wire, store in
            try await wire.send(Self.ready)
            agent.add("job-42", result: "All 3 volumes copied. Nothing failed.")
            agent.add("job-43", result: "Tests passed. Deploy is next.")
            _ = try await wire.next()
            _ = try await wire.next()
            try await wire.send(Self.details("job-42"))
            let frames = try await Self.untilDone(wire)
            XCTAssertEqual(frames.map { $0["type"] as? String },
                           ["agent.sentence", "agent.audio", "agent.sentence", "agent.audio",
                            "agent.sentence", "agent.audio", "agent.done"])
            XCTAssertEqual(frames[0]["text"] as? String, "Backup finished", "The headline comes first")
            XCTAssertEqual(frames[2]["text"] as? String, "All 3 volumes copied.")
            try await wire.heard(3)
            var stored = try await history(store, reaching: 1)
            XCTAssertEqual(stored, [.init(role: .assistant, content: "Backup finished\nAll 3 volumes copied. Nothing failed.")])
            try await wire.send(Self.details("job-43"))
            _ = try await Self.untilDone(wire)
            try await wire.heard(2)
            stored = try await history(store, reaching: 2)
            XCTAssertEqual(stored.last, .init(role: .assistant, content: "Backup finished Tests passed. [cut off]"))
            XCTAssertEqual(agent.replyCount, 0)
            XCTAssertTrue(agent.acks.isEmpty, "Details acknowledge nothing")
        }
    }

    func testKeepsTwentyPendingItemsAndNoDuplicates() async throws {
        let agent = NewsAgent()
        try await withServer(agent) { wire, _ in
            try await wire.send(Self.ready)
            for index in 1...21 { agent.add("n\(index)") }
            agent.add("n1")
            for index in 1...20 {
                let item = try await wire.next()
                XCTAssertEqual(item["id"] as? String, "n\(index)")
            }
            try await Self.waitUntil { agent.delivered == 22 }
            try await wire.send(Self.heard("n1"))
            agent.add("n1")
            agent.add("n22")
            let next = try await wire.next()
            XCTAssertEqual(next["id"] as? String, "n22", "Neither n21 nor a repeated n1 is relayed")
        }
    }

    /// The events body below is made up by hand from protocol/README.md, not captured from a
    /// real adapter; it still needs checking against one (such as Hermes).
    private static let madeUpEventsStream = """
        : keepalive
        event: converse.news
        data: {"id":"o-1","headline":"Build broke","result":"","source":"outside","urgent":true}

        event: converse.news
        data: {"id":"m-1","headline":"Backup finished"}

        event: converse.news
        data: {"id":"l-1","headline":"\(String(repeating: "h", count: 81))","result":"","source":"agent","urgent":false}

        data: {"id":"x-1","headline":"Not news","result":"","source":"agent","urgent":false}

        event: converse.news
        data: {"id":"job-42","headline":"Backup finished","result":"All 3 volumes copied.","source":"agent","urgent":false}


        """

    func testEventsClientPassesOnlyValidAgentItemsAndAcknowledges() async throws {
        let seen = AgentTests.Stub()
        let acked = AgentTests.Stub()
        try await withChatStub({ _ in Response(status: .internalServerError) }, routes: { app in
            app.get("v1", "converse", "events") { request -> Response in
                seen.path = request.url.path
                seen.auth = request.headers.first(name: .authorization) ?? ""
                return Response(status: .ok, headers: ["content-type": "text/event-stream"],
                                body: .init(string: Self.madeUpEventsStream))
            }
            app.post("v1", "converse", "events", ":id", "ack") { request -> HTTPStatus in
                acked.path = request.url.path
                acked.auth = request.headers.first(name: .authorization) ?? ""
                return .noContent
            }
        }) { agent in
            let (items, received) = AsyncStream<NewsItem>.makeStream()
            let task = Task { await agent.news { received.yield($0) } }
            var iterator = items.makeAsyncIterator()
            let first = await iterator.next()
            task.cancel()
            await task.value
            received.finish()
            XCTAssertEqual(first, NewsItem(id: "job-42", headline: "Backup finished", result: "All 3 volumes copied.", urgent: false))
            let rest = await iterator.next()
            XCTAssertNil(rest)
            XCTAssertEqual(seen.path, "/v1/converse/events")
            XCTAssertEqual(seen.auth, "Bearer secret")
            await agent.acknowledge(news: "job-42")
            XCTAssertEqual(acked.path, "/v1/converse/events/job-42/ack")
            XCTAssertEqual(acked.auth, "Bearer secret")
        }
    }

    func testReconnectWaitDoublesToSixtySeconds() {
        var wait: TimeAmount?
        var waits: [Int64] = []
        for _ in 0..<6 {
            wait = NewsBackoff.next(wait)
            waits.append(wait!.nanoseconds / 1_000_000_000)
        }
        XCTAssertEqual(waits, [5, 10, 20, 40, 60, 60])
    }

    func testParseFollowsTheProtocolExamples() throws {
        let examples = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../protocol/examples")
        func cases(_ name: String) throws -> [(String, ArraySlice<UInt8>)] {
            let list = try XCTUnwrap(JSONSerialization.jsonObject(
                with: Data(contentsOf: examples.appendingPathComponent(name))) as? [[String: Any]])
            return try list.map { entry in
                let data = try JSONSerialization.data(withJSONObject: XCTUnwrap(entry["data"]))
                return (entry["description"] as? String ?? "?", ArraySlice(data))
            }
        }
        for (description, data) in try cases("news.valid.json") {
            let source = (try JSONSerialization.jsonObject(with: Data(data)) as? [String: Any])?["source"] as? String
            switch NewsItem.parse(data) {
            case .item: XCTAssertEqual(source, "agent", description)
            case .outside: XCTAssertEqual(source, "outside", description)
            case .malformed: XCTFail("Rejected valid example: \(description)")
            }
        }
        for (description, data) in try cases("news.invalid.json") {
            XCTAssertEqual(NewsItem.parse(data), .malformed, description)
        }
        XCTAssertEqual(NewsItem.parse(ArraySlice(#"{"id":"j","headline":"   ","result":"","source":"agent","urgent":false}"#.utf8)),
                       .malformed, "A blank headline")
    }

    // MARK: Helpers

    private static func untilDone(_ wire: WireClient) async throws -> [[String: Any]] {
        var frames: [[String: Any]] = []
        while frames.last?["type"] as? String != "agent.done" { frames.append(try await wire.next()) }
        return frames
    }

    private static func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<100 where !condition() { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(condition())
    }

    private func withServer(
        _ agent: NewsAgent, history: HistoryStore? = nil, body: (WireClient, HistoryStore) async throws -> Void
    ) async throws {
        let store = try history ?? temporaryHistory()
        agent.history = store
        let app = try await Application.make(.testing)
        do {
            try configure(app, synthesize: { _ in Data([1, 2]) }, agent: agent, history: store)
            try await app.server.start(address: .hostname("127.0.0.1", port: 0))
            let port = try XCTUnwrap(app.http.server.shared.localAddress?.port)
            let wire = try await WireClient.connect(to: "ws://127.0.0.1:\(port)/conversation?phone=\(testPhone)")
            let watchdog = Task {
                try await Task.sleep(nanoseconds: 20_000_000_000)
                wire.close()
            }
            defer { watchdog.cancel() }
            try await body(wire, store)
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

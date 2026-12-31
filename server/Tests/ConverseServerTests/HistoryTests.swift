#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Vapor
import NIOCore
@testable import ConverseServer

/// Records every history the agent receives and replies "reply <n>". A user text of "slow"
/// waits until the turn is cancelled; `replySize` pads replies to that many bytes.
private final class RecordingAgent: Agent, @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [[ChatMessage]] = []
    let replySize: Int?

    init(replySize: Int? = nil) { self.replySize = replySize }

    var seen: [[ChatMessage]] { lock.lock(); defer { lock.unlock() }; return calls }

    private func record(_ history: [ChatMessage]) -> Int {
        lock.lock(); defer { lock.unlock() }
        calls.append(history)
        return calls.count
    }

    func reply(to history: [ChatMessage]) async throws -> String {
        let n = record(history)
        if history.last?.content == "slow" { try await Task.sleep(nanoseconds: 30_000_000_000) }
        if let replySize { return String(repeating: "r", count: replySize) }
        return "reply \(n)"
    }
}

final class HistoryTests: XCTestCase {
    // MARK: Settings

    func testHistorySettingsDefaultsAndBoundaries() throws {
        let directory = try temporaryHistoryDirectory()
        let config = try HistoryConfig(environment: ["CONVERSE_HISTORY_DIR": " \(directory.path) "])
        XCTAssertEqual(config.directory.standardizedFileURL.path, directory.standardizedFileURL.path)
        XCTAssertEqual(config.maxBytes, 1_048_576)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [], "The probe is removed")
        for bytes in [65_536, 16_777_216] {
            let config = try HistoryConfig(environment: [
                "CONVERSE_HISTORY_DIR": directory.path, "CONVERSE_HISTORY_MAX_BYTES": "\(bytes)",
            ])
            XCTAssertEqual(config.maxBytes, bytes)
        }
    }

    func testMissingOrInvalidHistorySettingsAreRejected() throws {
        let directory = try temporaryHistoryDirectory()
        let file = directory.appendingPathComponent("plain-file")
        try Data("x".utf8).write(to: file)
        let invalid: [[String: String]] = [
            [:],
            ["CONVERSE_HISTORY_DIR": ""],
            ["CONVERSE_HISTORY_DIR": " \t"],
            ["CONVERSE_HISTORY_DIR": directory.appendingPathComponent("missing").path],
            ["CONVERSE_HISTORY_DIR": file.path],
        ] + ["65535", "16777217", "0", "-1", "1e6", "", "lots"].map {
            ["CONVERSE_HISTORY_DIR": directory.path, "CONVERSE_HISTORY_MAX_BYTES": $0]
        }
        for environment in invalid {
            XCTAssertThrowsError(try HistoryConfig(environment: environment), "\(environment)") { error in
                let reason = (error as? Abort)?.reason ?? ""
                XCTAssertTrue(reason.hasPrefix("CONVERSE_HISTORY_"), reason)
                XCTAssertFalse(reason.contains("\n"))
            }
        }
    }

    func testUnwritableHistoryDirectoryIsRejected() throws {
        guard getuid() != 0 else { throw XCTSkip("root ignores directory permissions") }
        let directory = try temporaryHistoryDirectory()
        XCTAssertEqual(chmod(directory.path, 0o500), 0)
        defer { chmod(directory.path, 0o700) }
        XCTAssertThrowsError(try HistoryConfig(environment: ["CONVERSE_HISTORY_DIR": directory.path])) { error in
            XCTAssertEqual((error as? Abort)?.reason, "CONVERSE_HISTORY_DIR \(directory.path) is not writable")
        }
    }

    func testServerStartupRequiresHistoryDirectory() async throws {
        let app = try await Application.make(.testing)
        unsetenv("CONVERSE_HISTORY_DIR")
        XCTAssertThrowsError(try configure(app, synthesize: { _ in Data([0, 0]) }, agent: RecordingAgent())) { error in
            XCTAssertEqual((error as? Abort)?.reason, "CONVERSE_HISTORY_DIR must be set to a writable directory")
        }
        try await app.asyncShutdown()
    }

    // MARK: Store

    func testStoreFileLayoutModeAndRoundTrip() throws {
        let store = try temporaryHistory()
        let phone = try XCTUnwrap(HistoryStore.phoneKey(testPhone.uppercased()))
        XCTAssertEqual(phone, testPhone)
        XCTAssertNil(HistoryStore.phoneKey("not-a-uuid"))
        XCTAssertEqual(try store.load(phone: phone), [])
        XCTAssertTrue(try store.append(phone: phone, user: "héllo", reply: "hi"))
        XCTAssertTrue(try store.append(phone: phone, user: "again", reply: "yes"))
        XCTAssertEqual(try store.load(phone: phone).map(\.content), ["héllo", "hi", "again", "yes"])
        XCTAssertEqual(try store.load(phone: phone).map(\.role), [.user, .assistant, .user, .assistant])
        let fits = try store.fits(phone: phone, adding: 0)
        XCTAssertEqual(fits.bytes, 6 + 2 + 5 + 3, "UTF-8 bytes of message text")
        XCTAssertEqual(fits.count, 4)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.directory.path), ["\(testPhone).json"],
                       "One file per phone and no leftover temporary file")
        let path = store.directory.appendingPathComponent("\(testPhone).json").path
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as? [[String: String]]
        XCTAssertEqual(json?.first, ["role": "user", "content": "héllo"])
    }

    func testAppendOverCapStoresNothing() throws {
        let store = try temporaryHistory(maxBytes: 65_536)
        try store.append(phone: testPhone, user: String(repeating: "u", count: 30_000), reply: String(repeating: "a", count: 30_000))
        XCTAssertThrowsError(try store.append(phone: testPhone, user: "u", reply: String(repeating: "a", count: 5_536)))
        XCTAssertEqual(try store.fits(phone: testPhone, adding: 0).bytes, 60_000)
        try store.append(phone: testPhone, user: "u", reply: String(repeating: "a", count: 5_535))
        XCTAssertEqual(try store.fits(phone: testPhone, adding: 0).bytes, 65_536, "Exactly the cap is allowed")
    }

    func testOnlyTheCurrentOwnerAppends() throws {
        let store = try temporaryHistory()
        let first = NSObject(), second = NSObject()
        XCTAssertNil(store.claim(phone: testPhone, owner: first))
        XCTAssertTrue(store.claim(phone: testPhone, owner: second) === first)
        XCTAssertFalse(try store.append(phone: testPhone, user: "u", reply: "a", owner: first))
        store.release(phone: testPhone, owner: first)
        XCTAssertTrue(store.owns(phone: testPhone, owner: second), "A replaced owner cannot release")
        XCTAssertTrue(try store.append(phone: testPhone, user: "u", reply: "a", owner: second))
        XCTAssertEqual(try store.load(phone: testPhone).count, 2)
    }

    func testDeleteCommandRemovesOnlyHistoryFiles() throws {
        let store = try temporaryHistory()
        let other = "0a1b2c3d-0000-4000-8000-000000000001"
        try store.append(phone: testPhone, user: "u", reply: "a")
        try store.append(phone: other, user: "u", reply: "a")
        try Data().write(to: store.directory.appendingPathComponent("notes.txt"))
        let environment = ["CONVERSE_HISTORY_DIR": store.directory.path]
        XCTAssertEqual(ConverseServer.deleteHistory(environment: environment), 0)
        XCTAssertEqual(try store.load(phone: testPhone), [], "A live store reads the file again")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.directory.path), ["notes.txt"])
        XCTAssertEqual(try store.deleteAll(), 0)
        XCTAssertEqual(ConverseServer.deleteHistory(environment: [:]), 1, "Needs CONVERSE_HISTORY_DIR")
    }

    // MARK: Server

    func testHistoryContinuesAcrossConnectionsAndRestart() async throws {
        let directory = try temporaryHistoryDirectory()
        let store = HistoryStore(config: .init(directory: directory))
        let agent = RecordingAgent()
        try await withServer(agent: agent, history: store) { url in
            for word in ["one", "two"] {
                let socket = try await TestWebSocket.connect(to: url)
                try await self.turn(socket, word, store)
                socket.cancel(with: .normalClosure, reason: nil)
            }
        }
        let restarted = HistoryStore(config: .init(directory: directory))
        try await withServer(agent: agent, history: restarted) { url in
            let socket = try await TestWebSocket.connect(to: url)
            try await self.turn(socket, "three", restarted)
        }
        XCTAssertEqual(agent.seen[1].map(\.content), ["one", "reply 1", "two"])
        XCTAssertEqual(agent.seen[2].map(\.content), ["one", "reply 1", "two", "reply 2", "three"])
        XCTAssertEqual(agent.seen[2].map(\.role), [.user, .assistant, .user, .assistant, .user])
    }

    func testInterruptedTurnStoresNothing() async throws {
        let store = try temporaryHistory()
        try store.append(phone: testPhone, user: "before", reply: "kept")
        let agent = RecordingAgent()
        try await withServer(agent: agent, history: store) { url in
            let socket = try await TestWebSocket.connect(to: url)
            try await socket.send(.string(Self.userText("slow")))
            try await self.waitUntil { agent.seen.count == 1 }
            socket.cancel(with: .goingAway, reason: nil)
            try await Task.sleep(nanoseconds: 300_000_000)
        }
        XCTAssertEqual(try store.load(phone: testPhone).map(\.content), ["before", "kept"])
    }

    func testCapRejectsUserTextWithoutCallingAgent() async throws {
        let store = try temporaryHistory(maxBytes: 65_536)
        try store.append(phone: testPhone, user: String(repeating: "u", count: 32_000), reply: String(repeating: "a", count: 33_000))
        let agent = RecordingAgent()
        let logs = LogRecorder()
        try await withServer(agent: agent, history: store, logger: logs) { url in
            let socket = try await TestWebSocket.connect(to: url)
            try await socket.send(.string(Self.userText(String(repeating: "x", count: 537))))
            try await self.expectHistoryFull(socket)
        }
        XCTAssertEqual(agent.seen.count, 0, "The agent is not called")
        XCTAssertEqual(try store.fits(phone: testPhone, adding: 0).bytes, 65_000)
        let full = try XCTUnwrap(logs.entries.first { $0.message == "Conversation history is full" })
        XCTAssertEqual(full.level, .error)
        XCTAssertEqual(full.metadata["cap"], "65536")
        XCTAssertEqual(full.metadata["historyBytes"], "65000")
        XCTAssertEqual(full.metadata["historyMessages"], "2")
    }

    func testReplyOverCapIsSpokenThenHistoryFull() async throws {
        let store = try temporaryHistory(maxBytes: 65_536)
        try store.append(phone: testPhone, user: String(repeating: "u", count: 30_000), reply: String(repeating: "a", count: 30_000))
        let agent = RecordingAgent(replySize: 5_535)
        try await withServer(agent: agent, history: store) { url in
            let socket = try await TestWebSocket.connect(to: url)
            try await socket.send(.string(Self.userText("hi")))
            var types: [String] = []
            while let type = try await frame(socket)["type"] as? String, type != "agent.done" { types.append(type) }
            // 5,535 bytes without a space: two sentences of at most 4,096 bytes.
            XCTAssertEqual(types, ["agent.sentence", "agent.audio", "agent.sentence", "agent.audio"])
            try await self.expectHistoryFull(socket)
        }
        XCTAssertEqual(agent.seen.count, 1)
        XCTAssertEqual(try store.load(phone: testPhone).count, 2, "Nothing is stored")
    }

    func testNewerConnectionTakesOverAndOlderTurnStoresNothing() async throws {
        let store = try temporaryHistory()
        let agent = RecordingAgent()
        try await withServer(agent: agent, history: store) { url in
            let first = try await TestWebSocket.connect(to: url)
            try await first.send(.string(Self.userText("slow")))
            try await self.waitUntil { agent.seen.count == 1 }
            let second = try await TestWebSocket.connect(to: url)
            do {
                _ = try await first.receive()
                XCTFail("The older connection must close")
            } catch {
                XCTAssertEqual(first.closeCode, .normalClosure)
            }
            try await self.turn(second, "fresh", store)
        }
        XCTAssertEqual(agent.seen[1].map(\.content), ["fresh"], "The interrupted turn was not stored")
        XCTAssertEqual(try store.load(phone: testPhone).map(\.content), ["fresh", "reply 2"])
    }

    func testDeleteHistoryWhileServerRuns() async throws {
        let store = try temporaryHistory()
        let agent = RecordingAgent()
        try await withServer(agent: agent, history: store) { url in
            let socket = try await TestWebSocket.connect(to: url)
            try await self.turn(socket, "one", store)
            XCTAssertEqual(ConverseServer.deleteHistory(environment: ["CONVERSE_HISTORY_DIR": store.directory.path]), 0)
            try await self.turn(socket, "two", store)
        }
        XCTAssertEqual(agent.seen[1].map(\.content), ["two"])
    }

    func testConnectionWithoutValidPhoneIsRefusedBeforeUpgrade() async throws {
        try await withServer(agent: RecordingAgent(), history: try temporaryHistory()) { url in
            let port = try XCTUnwrap(url.port)
            for query in ["", "?phone=", "?phone=not-a-uuid", "?other=\(testPhone)"] {
                let http = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/conversation\(query)"))
                let (_, response) = try await URLSession.shared.data(from: http)
                XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 400, query)
            }
        }
    }

    func testTurnLogsCarryHistorySizesAndNoWords() async throws {
        let store = try temporaryHistory()
        let logs = LogRecorder()
        try await withServer(agent: RecordingAgent(), history: store, logger: logs) { url in
            let socket = try await TestWebSocket.connect(to: url)
            try await self.turn(socket, "zebra", store)
            try await self.turn(socket, "giraffe", store)
        }
        let started = logs.entries.filter { $0.message == "Turn started" }
        XCTAssertEqual(started.map { $0.metadata["historyMessages"] }, ["0", "2"])
        XCTAssertEqual(started.map { $0.metadata["historyBytes"] }, ["0", "\("zebra".utf8.count + "reply 1".utf8.count)"])
        let replied = logs.entries.filter { $0.message == "Agent replied" }
        XCTAssertEqual(replied.map { $0.metadata["historyMessages"] }, ["0", "2"])
        for entry in logs.entries {
            for word in ["zebra", "giraffe", "reply 1"] {
                XCTAssertFalse(entry.message.contains(word))
                XCTAssertFalse(entry.metadata.values.contains { $0.contains(word) })
            }
        }
    }

    // MARK: Helpers

    private static func userText(_ text: String) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: ["type": "user.text", "text": text]), as: UTF8.self)
    }

    private func frame(_ socket: TestWebSocket) async throws -> [String: Any] {
        guard case .string(let text) = try await socket.receive() else { throw ConversationError.invalidMessage }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    /// One whole turn: agent.sentence, then audio, then agent.done, then the heard report.
    /// Returns once `store` holds the turn.
    private func turn(_ socket: TestWebSocket, _ text: String, _ store: HistoryStore) async throws {
        let before = try store.load(phone: testPhone).count
        try await socket.send(.string(Self.userText(text)))
        let text = try await frame(socket)
        XCTAssertEqual(text["type"] as? String, "agent.sentence")
        var done = try await frame(socket)
        while done["type"] as? String != "agent.done" { done = try await frame(socket) }
        try await socket.send(.string(heardFrame(try XCTUnwrap(done["sentences"] as? Int))))
        try await waitUntil { (try? store.load(phone: testPhone).count) == before + 2 }
    }

    private func expectHistoryFull(_ socket: TestWebSocket) async throws {
        let full = try await frame(socket)
        XCTAssertEqual(full as NSDictionary, ["type": "history.full"] as NSDictionary)
        do {
            _ = try await socket.receive()
            XCTFail("The connection must close after history.full")
        } catch {
            XCTAssertEqual(socket.closeCode, .normalClosure)
        }
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<100 where !condition() { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(condition())
    }

    private func withServer(
        agent: any Agent, history: HistoryStore, logger: LogRecorder? = nil,
        body: (URL) async throws -> Void
    ) async throws {
        let app = try await Application.make(.testing)
        if let logger { app.logger = Logger(label: "test", factory: { _ in logger }) }
        do {
            try configure(app, synthesize: { _ in Data([0, 0]) }, agent: agent, history: history)
            try await app.server.start(address: .hostname("127.0.0.1", port: 0))
            let port = try XCTUnwrap(app.http.server.shared.localAddress?.port)
            try await body(try XCTUnwrap(URL(string: "ws://127.0.0.1:\(port)/conversation?phone=\(testPhone.uppercased())")))
            await app.server.shutdown()
            try await app.asyncShutdown()
        } catch {
            await app.server.shutdown()
            try? await app.asyncShutdown()
            throw error
        }
    }
}

private final class LogRecorder: LogHandler, @unchecked Sendable {
    struct Entry { let level: Logger.Level; let message: String; let metadata: [String: String] }
    private let lock = NSLock()
    private var stored: [Entry] = []
    var logLevel: Logger.Level = .trace
    var metadata: Logger.Metadata = [:]
    subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }
    var entries: [Entry] { lock.lock(); defer { lock.unlock() }; return stored }

    func log(level: Logger.Level, message: Logger.Message, metadata: Logger.Metadata?, source: String, file: String, function: String, line: UInt) {
        let merged = (metadata ?? [:]).mapValues { "\($0)" }
        lock.lock(); stored.append(Entry(level: level, message: "\(message)", metadata: merged)); lock.unlock()
    }
}

import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import ConverseCore

/// Finished-work news during an open conversation: chime, headline, `details` and `later`.
@MainActor
final class NewsTests: XCTestCase {
    private var transport: FakeTransport!
    private var speech: FakeSpeech!
    private var retry: FakeTimer!
    private var speaker: FakeSpeaker!
    private var tones: FakeTones!
    private var player: FakePlayer!
    private var call: FakeCall!
    private var session: SessionController!

    /// A connected session with an open conversation, listening.
    private func startListening() async throws {
        let name = "ConverseNewsTests.\(UUID().uuidString)"
        transport = FakeTransport()
        speech = FakeSpeech()
        retry = FakeTimer()
        speaker = FakeSpeaker()
        tones = FakeTones()
        player = FakePlayer()
        call = FakeCall()
        session = SessionController(defaults: UserDefaults(suiteName: name)!, transport: transport,
                                    recognition: speech, timer: FakeTimer(), silenceTimer: FakeTimer(),
                                    player: player, call: call, retryTimer: retry, windowTimer: FakeTimer(),
                                    connectTimer: FakeTimer(), speaker: speaker, tones: tones)
        addTeardownBlock { [session] in
            await MainActor.run { session?.disconnect() }
            UserDefaults(suiteName: name)?.removePersistentDomain(forName: name)
        }
        session.serverURL = "ws://100.100.100.100:8080/conversation"
        await session.connect()
        await session.startConversation()
        XCTAssertEqual(session.state, .recording)
        try await waitUntil("news.ready") { self.transport.readies == 1 }
    }

    private func waitUntil(_ named: String, _ condition: @escaping () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTFail("Timed out: \(named)")
    }

    private func settle() async { for _ in 0..<40 { await Task.yield() } }

    /// Hands frames to the receive loop and waits until it has read them all.
    private func deliver(_ frames: URLSessionWebSocketTask.Message...) async throws {
        transport.frames += frames
        try await waitUntil("frames read") { self.transport.frames.isEmpty }
        await settle()
    }

    private func item(_ id: String = "job-1", _ headline: String = "Backup finished") -> URLSessionWebSocketTask.Message {
        .string(#"{"type":"news.item","id":"\#(id)","headline":"\#(headline)","source":"agent","urgent":false}"#)
    }

    private let reply: [URLSessionWebSocketTask.Message] = [
        .string(#"{"type":"agent.sentence","index":0,"text":"Hi."}"#),
        .string(#"{"type":"agent.audio","sequence":0,"sentence":0,"data":"AAA="}"#),
    ]
    private let done = URLSessionWebSocketTask.Message.string(#"{"type":"agent.done","sentences":1,"chunks":1}"#)

    /// Each sent frame as its type, with its id or sentence count.
    private var sent: [String] {
        transport.sent.map { text in
            let json = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
            let type = json["type"] as? String ?? "?"
            if let id = json["id"] as? String { return "\(type) \(id)" }
            if let sentences = json["sentences"] as? Int { return "\(type) \(sentences)" }
            return type
        }
    }

    /// The headline finishes and its `news.heard` has gone out.
    private func hearHeadline(_ id: String = "job-1") async throws {
        let before = transport.sent.count
        speaker.finishSpeaking()
        try await waitUntil("news.heard") { self.transport.sent.count > before }
        XCTAssertEqual(sent.last, "news.heard \(id)")
    }

    // MARK: Opting in

    func testNewsReadyIsSentOnConnectAndOnReconnect() async throws {
        try await startListening()
        XCTAssertTrue(transport.sent.isEmpty)
        transport.onDisconnect?(.closeCode(1006))
        await settle()
        XCTAssertEqual(session.state, .reconnecting)
        retry.fire()
        try await waitUntil("reconnected") { self.session.state == .recording }
        try await waitUntil("news.ready again") { self.transport.readies == 2 }
    }

    // MARK: Quiet moments

    func testItemWhileListeningPlaysChimeAndHeadlineOnceAndSendsOneHeard() async throws {
        try await startListening()
        try await deliver(item())
        XCTAssertEqual(tones.plays, [.chime])
        XCTAssertEqual(speaker.headlines, ["Backup finished"])
        XCTAssertTrue(transport.sent.isEmpty, "Nothing is sent before the headline finishes")
        XCTAssertEqual(session.state, .recording, "The microphone stays open")
        try await hearHeadline()
        speech.text = ""
        await session.submitCapture()
        await settle()
        XCTAssertEqual(session.state, .recording)
        XCTAssertEqual(speaker.headlines, ["Backup finished"], "A heard item is not played again")
        XCTAssertEqual(tones.plays, [.chime])
        XCTAssertEqual(sent, ["news.heard job-1"])
    }

    func testItemHeldWhileMutedPlaysOnUnmute() async throws {
        try await startListening()
        call.setMuted(true)
        try await deliver(item())
        XCTAssertTrue(speaker.headlines.isEmpty)
        XCTAssertTrue(tones.plays.isEmpty)
        call.setMuted(false)
        try await waitUntil("headline after unmute") { self.speaker.headlines == ["Backup finished"] }
        XCTAssertEqual(tones.plays, [.chime])
    }

    func testMutingDuringTheHeadlineStopsItAndKeepsItUnheard() async throws {
        try await startListening()
        try await deliver(item())
        call.setMuted(true)
        XCTAssertEqual(tones.stops, 1)
        speaker.finishSpeaking()
        await settle()
        XCTAssertTrue(transport.sent.isEmpty)
        call.setMuted(false)
        try await waitUntil("played again") { self.speaker.headlines.count == 2 }
    }

    func testItemsHeldDuringATurnPlayOnlyAfterTheReplyHasFinished() async throws {
        try await startListening()
        player.holdEnd = true
        await session.submitCapture()
        XCTAssertEqual(session.state, .waiting)
        try await deliver(item("job-1", "First"))
        XCTAssertTrue(speaker.headlines.isEmpty, "Held while waiting")
        try await deliver(reply[0], reply[1])
        player.onStarted?()
        await settle()
        XCTAssertEqual(session.state, .playing)
        try await deliver(item("job-2", "Second"), done)
        try await waitUntil("end stream pending") { self.player.pendingEnd != nil }
        XCTAssertTrue(speaker.headlines.isEmpty, "Held while playing")
        XCTAssertEqual(tones.plays, [.submitted])
        player.drain()
        try await waitUntil("first headline") { self.speaker.headlines == ["First"] }
        XCTAssertEqual(session.state, .recording)
        XCTAssertEqual(sent, ["user.text", "user.heard 1"])
        try await hearHeadline("job-1")
        XCTAssertEqual(speaker.headlines, ["First", "Second"], "The next item follows at once")
        try await hearHeadline("job-2")
        XCTAssertEqual(tones.plays, [.submitted, .chime, .chime])
    }

    func testItemWaitsWhileWordsAreInTheUtterance() async throws {
        try await startListening()
        speech.onSpeech?()
        try await deliver(item())
        XCTAssertTrue(speaker.headlines.isEmpty)
        speech.text = ""
        await session.submitCapture()
        try await waitUntil("next quiet moment") { self.speaker.headlines == ["Backup finished"] }
    }

    // MARK: Answers

    func testDetailsSendsNewsDetailsAndWaitsForTheReply() async throws {
        try await startListening()
        try await deliver(item())
        try await hearHeadline()
        speech.text = " DeTaiLs. "
        await session.submitCapture()
        XCTAssertEqual(sent, ["news.heard job-1", "news.details job-1"])
        XCTAssertEqual(session.state, .waiting)
        XCTAssertEqual(tones.plays, [.chime, .submitted])
        try await deliver(reply[0], reply[1], done)
        try await waitUntil("listening after details") { self.session.state == .recording }
        XCTAssertEqual(sent, ["news.heard job-1", "news.details job-1", "user.heard 1"])
    }

    func testLaterSendsNothingAndKeepsListening() async throws {
        try await startListening()
        try await deliver(item())
        try await hearHeadline()
        let starts = speech.starts
        speech.text = "Later!"
        await session.submitCapture()
        await settle()
        XCTAssertEqual(sent, ["news.heard job-1"])
        XCTAssertEqual(session.state, .recording)
        XCTAssertEqual(speech.starts, starts + 1)
        XCTAssertEqual(tones.plays, [.chime, .submitted])
        speech.text = "details"
        await session.submitCapture()
        XCTAssertEqual(sent, ["news.heard job-1", "user.text"], "Only the first utterance answers")
    }

    func testOtherWordsAreANormalTurn() async throws {
        try await startListening()
        try await deliver(item())
        try await hearHeadline()
        speech.text = "details please"
        await session.submitCapture()
        XCTAssertEqual(sent, ["news.heard job-1", "user.text"])
        XCTAssertEqual(session.state, .waiting)
    }

    // MARK: Interruptions

    func testWordsDuringTheHeadlineStopItAndItPlaysAgainLater() async throws {
        try await startListening()
        try await deliver(item())
        let stops = speaker.stops
        speech.onSpeech?()
        XCTAssertEqual(speaker.stops, stops + 1)
        XCTAssertEqual(tones.stops, 1)
        speaker.finishSpeaking()
        await settle()
        XCTAssertTrue(transport.sent.isEmpty, "Not heard")
        speech.text = ""
        await session.submitCapture()
        try await waitUntil("played again") { self.speaker.headlines.count == 2 }
        XCTAssertEqual(tones.plays, [.chime, .chime])
        try await hearHeadline()
        XCTAssertEqual(sent, ["news.heard job-1"])
    }

    func testEndingWithAnItemUnheardSendsNothingAndItPlaysInTheNextConversation() async throws {
        try await startListening()
        try await deliver(item())
        session.endConversation()
        XCTAssertEqual(tones.stops, 1)
        speaker.finishSpeaking()
        await settle()
        XCTAssertTrue(transport.sent.isEmpty)
        XCTAssertEqual(session.state, .ready)
        await session.startConversation()
        try await waitUntil("played in the next conversation") { self.speaker.headlines.count == 2 }
        try await hearHeadline()
    }

    func testHistoryFullAfterHeardEndsTheConversation() async throws {
        try await startListening()
        try await deliver(item())
        try await hearHeadline()
        try await deliver(.string(#"{"type":"history.full"}"#))
        try await waitUntil("history full") { self.session.error == .historyFull }
        XCTAssertEqual(speaker.phrases, [.historyFull])
        XCTAssertFalse(session.isConversationActive)
        XCTAssertNil(retry.action)
    }

    // MARK: Validation

    func testMalformedItemFailsTheConnection() async throws {
        let long = String(repeating: "a", count: 81)
        for frame in [
            #"{"type":"news.item","id":"job-1","headline":"Done","source":"agent","urgent":false,"result":"x"}"#,
            #"{"type":"news.item","id":"job-1","headline":"\#(long)","source":"agent","urgent":false}"#,
            #"{"type":"news.item","id":"job 1","headline":"Done","source":"agent","urgent":false}"#,
        ] {
            try await startListening()
            try await deliver(.string(frame))
            try await waitUntil("receive failed") { self.session.error == .receiveFailed }
            XCTAssertTrue(speaker.headlines.isEmpty)
        }
    }

    func testNewsItemRules() throws {
        func parse(_ json: String) throws -> ResponseAccumulator.NewsItem? { try ResponseAccumulator.news(.string(json)) }
        let id64 = String(repeating: "~", count: 64)
        let headline80 = String(repeating: "🙂", count: 80)
        XCTAssertEqual(try parse(#"{"type":"news.item","id":"\#(id64)","headline":"\#(headline80)","source":"outside","urgent":true}"#),
                       .init(id: id64, headline: headline80, urgent: true))
        XCTAssertNil(try parse(#"{"type":"agent.done","sentences":1,"chunks":1}"#))
        XCTAssertNil(try parse("not json"))
        for bad in [
            #"{"type":"news.item","id":"\#(id64)~","headline":"Done","source":"agent","urgent":false}"#,
            #"{"type":"news.item","id":"","headline":"Done","source":"agent","urgent":false}"#,
            #"{"type":"news.item","id":"job-1","headline":"   ","source":"agent","urgent":false}"#,
            #"{"type":"news.item","id":"job-1","headline":"Done","source":"other","urgent":false}"#,
            #"{"type":"news.item","id":"job-1","headline":"Done","source":"agent","urgent":"no"}"#,
            #"{"type":"news.item","id":"job-1","headline":"Done","source":"agent"}"#,
        ] {
            XCTAssertThrowsError(try parse(bad), bad)
        }
        XCTAssertTrue(ResponseAccumulator.isHistoryFull(.string(#"{"type":"history.full"}"#)))
        XCTAssertFalse(ResponseAccumulator.isHistoryFull(.string(#"{"type":"history.full","x":1}"#)))
    }
}

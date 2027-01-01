import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import ConverseCore

final class ResponseDecodingTests: XCTestCase {
    private func frame(_ object: [String: Any]) throws -> URLSessionWebSocketTask.Message {
        .string(String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self))
    }
    private func text(_ index: Int = 0, _ text: String = "You said: hello") throws -> URLSessionWebSocketTask.Message {
        try frame(["type": "agent.sentence", "index": index, "text": text])
    }
    private func audio(_ bytes: Int = 2, sequence: Int = 0, sentence: Int = 0) throws -> URLSessionWebSocketTask.Message {
        try frame(["type": "agent.audio", "sequence": sequence, "sentence": sentence,
                   "data": Data(repeating: 128, count: bytes).base64EncodedString()])
    }
    private func done(_ count: Int, sentences: Int = 1) throws -> URLSessionWebSocketTask.Message {
        try frame(["type": "agent.done", "sentences": sentences, "chunks": count])
    }

    func testAudioIsEmittedPerChunkAndDoneOnlyOnMatchingCount() throws {
        var response = ResponseAccumulator()
        XCTAssertEqual(try response.consume(text()), .sentence)
        XCTAssertEqual(try response.consume(audio()), .audio(Data(repeating: 128, count: 2)))
        XCTAssertEqual(try response.consume(audio(4, sequence: 1)), .audio(Data(repeating: 128, count: 4)))
        XCTAssertEqual(try response.consume(done(2)), .done)
    }

    func testSentencesWithAudioInOrderAreAccepted() throws {
        var response = ResponseAccumulator()
        XCTAssertEqual(try response.consume(text(0, "One.")), .sentence)
        XCTAssertEqual(try response.consume(audio(sequence: 0, sentence: 0)), .audio(Data(repeating: 128, count: 2)))
        XCTAssertEqual(try response.consume(audio(sequence: 1, sentence: 0)), .audio(Data(repeating: 128, count: 2)))
        XCTAssertEqual(try response.consume(text(1, "Two.")), .sentence)
        XCTAssertEqual(try response.consume(audio(sequence: 2, sentence: 1)), .audio(Data(repeating: 128, count: 2)))
        XCTAssertEqual(try response.consume(done(3, sentences: 2)), .done)
        var longest = ResponseAccumulator()
        XCTAssertEqual(try longest.consume(text(0, String(repeating: "é", count: 2048))), .sentence, "4096 bytes fit")
    }

    func testOutOfOrderSentencesAndAudioAreRejected() throws {
        let cases: [(String, [URLSessionWebSocketTask.Message])] = [
            ("first index not 0", [try text(1)]),
            ("skipped index", [try text(0), try audio(), try text(2)]),
            ("repeated index", [try text(0), try audio(), try text(0)]),
            ("sentence before the previous one has audio", [try text(0), try text(1)]),
            ("audio tagged with an old sentence", [try text(0), try audio(), try text(1), try audio(sequence: 1, sentence: 0)]),
            ("audio tagged with a future sentence", [try text(0), try audio(sentence: 1)]),
            ("audio without its sentence key", [try text(0), try frame(["type": "agent.audio", "sequence": 0, "data": "AAA="])]),
            ("done with too few sentences", [try text(0), try audio(), try text(1), try audio(sequence: 1, sentence: 1), try done(2)]),
            ("done with too many sentences", [try text(0), try audio(), try done(1, sentences: 2)]),
            ("done before the last sentence has audio", [try text(0), try audio(), try text(1), try done(1, sentences: 2)]),
            ("done without sentences", [try text(0), try audio(), try frame(["type": "agent.done", "chunks": 1])]),
            ("sentence over 4096 bytes", [try text(0, String(repeating: "é", count: 2048) + "x")]),
            ("blank sentence", [try text(0, " \n ")]),
            ("legacy agent.text", [try frame(["type": "agent.text", "text": "hello"])]),
            ("history.full after a sentence", [try text(0), try frame(["type": "history.full"])]),
            ("agent.failed before any audio", [try text(0), try frame(["type": "agent.failed"])]),
            ("agent.failed first", [try frame(["type": "agent.failed"])]),
            ("agent.failed with extra keys", [try text(0), try audio(), try frame(["type": "agent.failed", "reason": "x"])]),
            ("frame after agent.failed", [try text(0), try audio(), try frame(["type": "agent.failed"]), try audio(sequence: 1)]),
        ]
        for (name, frames) in cases {
            var response = ResponseAccumulator()
            for frame in frames.dropLast() { _ = try response.consume(frame) }
            XCTAssertThrowsError(try response.consume(frames.last!), name)
        }
    }

    func testStatusIsAcceptedBeforeCompletionWithoutChangingCounts() throws {
        func status(_ text: String) throws -> URLSessionWebSocketTask.Message { try frame(["type": "agent.status", "text": text]) }
        var response = ResponseAccumulator()
        XCTAssertEqual(try response.consume(status("Reading the file")), .status("Reading the file"))
        XCTAssertEqual(try response.consume(text()), .sentence)
        XCTAssertEqual(try response.consume(status(String(repeating: "é", count: 80))), .status(String(repeating: "é", count: 80)))
        XCTAssertEqual(try response.consume(audio()), .audio(Data(repeating: 128, count: 2)))
        XCTAssertEqual(try response.consume(status("Still going")), .status("Still going"))
        XCTAssertEqual(try response.consume(done(1)), .done)
        XCTAssertThrowsError(try response.consume(status("After done")), "A status after completion")
        let invalid: [(String, URLSessionWebSocketTask.Message)] = [
            ("extra key", try frame(["type": "agent.status", "text": "Hi", "index": 0])),
            ("missing text", try frame(["type": "agent.status"])),
            ("empty text", try status("")),
            ("blank text", try status("  ")),
            ("81 characters", try status(String(repeating: "a", count: 81))),
        ]
        for (name, message) in invalid {
            var fresh = ResponseAccumulator()
            XCTAssertThrowsError(try fresh.consume(message), name)
        }
    }

    func testFailedAfterAudioIsAccepted() throws {
        var response = ResponseAccumulator()
        _ = try response.consume(text(0, "One."))
        _ = try response.consume(audio())
        _ = try response.consume(text(1, "Two."))
        XCTAssertEqual(try response.consume(frame(["type": "agent.failed"])), .failed)
    }

    func testCancelledIsAcceptedOnlyAfterTheHeardReportAndBeforeDone() throws {
        let cancelled = try frame(["type": "agent.cancelled"])
        var response = ResponseAccumulator()
        _ = try response.consume(text())
        _ = try response.consume(audio())
        XCTAssertEqual(response.sentences, 1)
        response.heardReported()
        XCTAssertEqual(try response.consume(cancelled), .cancelled)
        XCTAssertThrowsError(try response.consume(cancelled), "twice")
        XCTAssertThrowsError(try response.consume(frame(["type": "history.full"])), "history.full after cancelled")
        XCTAssertThrowsError(try response.consume(audio(sequence: 1)), "audio after cancelled")
        let cases: [(String, Bool, [URLSessionWebSocketTask.Message])] = [
            ("without a report", false, [try text(), try audio(), cancelled]),
            ("first frame without a report", false, [cancelled]),
            ("with extra keys", true, [try text(), try audio(), try frame(["type": "agent.cancelled", "x": 1])]),
            ("after agent.done", true, [try text(), try audio(), try done(1), cancelled]),
        ]
        for (name, reported, frames) in cases {
            var response = ResponseAccumulator()
            if reported { response.heardReported() }
            for frame in frames.dropLast() { _ = try response.consume(frame) }
            XCTAssertThrowsError(try response.consume(frames.last!), name)
        }
        var early = ResponseAccumulator()
        early.heardReported()
        XCTAssertEqual(try early.consume(cancelled), .cancelled, "A report before any audio may be cancelled too")
    }

    func testHistoryFullIsAcceptedOnlyAsTheExactFirstFrame() throws {
        var response = ResponseAccumulator()
        XCTAssertEqual(try response.consume(frame(["type": "history.full"])), .historyFull)
        XCTAssertThrowsError(try response.consume(text()))
        for message in [try frame(["type": "history.full", "extra": 1]),
                        try frame(["type": "history.full", "text": "x"])] {
            var fresh = ResponseAccumulator()
            XCTAssertThrowsError(try fresh.consume(message))
        }
        var afterText = ResponseAccumulator()
        _ = try afterText.consume(text())
        XCTAssertThrowsError(try afterText.consume(frame(["type": "history.full"])))
        var afterAudio = ResponseAccumulator()
        _ = try afterAudio.consume(text())
        _ = try afterAudio.consume(audio())
        XCTAssertThrowsError(try afterAudio.consume(frame(["type": "history.full"])))
    }

    func testOneHistoryFullIsAcceptedAfterDone() throws {
        var response = ResponseAccumulator()
        _ = try response.consume(text())
        _ = try response.consume(audio())
        XCTAssertFalse(response.finishedReply)
        XCTAssertEqual(try response.consume(done(1)), .done)
        XCTAssertTrue(response.finishedReply)
        var other = response
        XCTAssertThrowsError(try other.consume(audio(sequence: 1)), "Only history.full may follow done")
        XCTAssertThrowsError(try other.consume(frame(["type": "history.full", "extra": 1])))
        XCTAssertEqual(try response.consume(frame(["type": "history.full"])), .historyFull)
        XCTAssertThrowsError(try response.consume(frame(["type": "history.full"])), "A second history.full")
        XCTAssertThrowsError(try response.consume(text()))
    }

    func testMalformedFramesAndUnexpectedOrderAreRejected() throws {
        let invalid: [URLSessionWebSocketTask.Message] = [
            .string("{"), .string("[]"), .data(Data()),
            .string(String(repeating: "x", count: 32769)),
            .string("{\"type\":\"agent.sentence\",\"index\":0,\"text\":\"\(String(repeating: "👋", count: 8192))\"}"),
            try frame(["type": "user.text", "text": "hello"]),
            try frame(["type": "agent.sentence", "index": 0, "text": ""]),
            try frame(["type": "agent.sentence", "index": 0, "text": "hello", "extra": true]),
            try frame(["type": "agent.sentence", "index": 0, "text": 7]),
            try audio(), try done(0)
        ]
        for message in invalid {
            var response = ResponseAccumulator()
            XCTAssertThrowsError(try response.consume(message))
        }
        for message in [try text(), try audio(sequence: 1), try audio(sequence: -1),
                        try audio(0), try audio(1), try audio(16386), try done(0),
                        try frame(["type": "agent.audio", "sequence": true, "sentence": 0, "data": "AAA="]),
                        try frame(["type": "agent.audio", "sequence": 0.5, "sentence": 0, "data": "AAA="]),
                        try frame(["type": "agent.audio", "sequence": 0, "sentence": 0, "data": "!AAA="]),
                        try frame(["type": "agent.audio", "sequence": 0, "sentence": 0, "data": NSNull()])] {
            var response = ResponseAccumulator()
            _ = try response.consume(text())
            XCTAssertThrowsError(try response.consume(message))
        }
    }

    func testDuplicateSequenceAndIncorrectDoneCountsAreRejected() throws {
        for message in [try audio(), try audio(sequence: 2), try done(0), try done(2),
                        try frame(["type": "agent.done", "sentences": 1, "chunks": true]),
                        try frame(["type": "agent.done", "sentences": 1, "chunks": 1, "extra": 0])] {
            var response = ResponseAccumulator()
            _ = try response.consume(text())
            _ = try response.consume(audio())
            XCTAssertThrowsError(try response.consume(message))
        }
    }

    func testStrictAudioKeysTypesAndPostDoneFrames() throws {
        for object: [String: Any] in [
            ["type": "agent.audio", "sequence": 0, "sentence": 0, "data": "AAA=", "extra": false],
            ["type": "agent.audio", "sequence": 0],
            ["type": "agent.audio", "data": "AAA="],
            ["type": "agent.audio", "sequence": "0", "sentence": 0, "data": "AAA="],
            ["type": "agent.audio", "sequence": 0, "sentence": 0, "data": 7],
            ["type": "agent.done", "sentences": 1, "chunks": "1"],
            ["type": "agent.done", "sentences": 1, "chunks": 0.5],
            ["type": "agent.done", "sentences": 1, "chunks": NSNull()]
        ] {
            var response = ResponseAccumulator()
            _ = try response.consume(text())
            if object["type"] as? String == "agent.done" { _ = try response.consume(audio()) }
            XCTAssertThrowsError(try response.consume(frame(object)))
        }
        for message in [try text(), try audio(sequence: 1), try done(1)] {
            var response = ResponseAccumulator()
            _ = try response.consume(text())
            _ = try response.consume(audio())
            _ = try response.consume(done(1))
            XCTAssertThrowsError(try response.consume(message), "Every frame after EOF is invalid")
        }
    }

    func testIncrementalEventsAtExactJSONBoundary() throws {
        var response = ResponseAccumulator()
        let textFrame = #"{"type":"agent.sentence","index":0,"text":"x"}"#
        _ = try response.consume(.string(textFrame + String(repeating: " ", count: 32_768 - textFrame.utf8.count)))
        for sequence in 0..<3 {
            XCTAssertEqual(try response.consume(audio(16_384, sequence: sequence)),
                           .audio(Data(repeating: 128, count: 16_384)))
        }
        XCTAssertEqual(try response.consume(done(3)), .done)
        var overflow = ResponseAccumulator()
        XCTAssertThrowsError(try overflow.consume(.string(textFrame + String(repeating: " ", count: 32_769 - textFrame.utf8.count))))
    }

    func testExactChunkAndBufferLimitsAndOverflow() throws {
        var response = ResponseAccumulator()
        _ = try response.consume(text())
        for sequence in 0..<512 {
            XCTAssertEqual(try response.consume(audio(16384, sequence: sequence)), .audio(Data(repeating: 128, count: 16384)))
        }
        var overflowing = response
        XCTAssertThrowsError(try overflowing.consume(audio(2, sequence: 512)))
        XCTAssertEqual(try response.consume(done(512)), .done)
    }
}

@MainActor
final class ResponseLifecycleTests: XCTestCase {
    private var transport: ResponseTransport!
    private var player: ResponsePlayer!
    private var speech: ResponseSpeech!
    private var call: FakeCall!
    private var session: SessionController!
    private var logs: [String] = []
    private var notices: [String] = []
    private var events = AsyncTestGate()

    private func setup() async {
        session?.disconnect()
        events = AsyncTestGate()
        transport = ResponseTransport(events: events)
        player = ResponsePlayer(events: events)
        speech = ResponseSpeech(events: events)
        call = FakeCall()
        speech.isReplyPlaying = { [weak self] in self?.session.state == .playing }
        let name = "ResponseTests.\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        session = SessionController(defaults: defaults, transport: transport, recognition: speech,
                                    timer: DeadlineTimer(), silenceTimer: DeadlineTimer(), player: player, call: call,
                                    retryTimer: DeadlineTimer(), windowTimer: DeadlineTimer(), connectTimer: DeadlineTimer(), speaker: FakeSpeaker(), tones: FakeTones(),
                                    log: { [weak self] level, message in if level == .error { self?.logs.append(message) } else { self?.notices.append(message) } })
        addTeardownBlock { [session, transport, player, speech] in
            await MainActor.run {
                session?.disconnect()
                transport?.onReceive = nil
                transport?.onWaiting = nil
                player?.onEnqueue = nil
                player?.onEnd = nil
                player?.onStarted = nil
                player?.onFailure = nil
                speech?.onStart = nil
            }
        }
        session.serverURL = "ws://localhost:8080/conversation"
        await session.connect()
    }

    private func milestone(_ name: String, file: StaticString = #filePath, line: UInt = #line,
                           until predicate: () -> Bool) async {
        do { try await events.wait(until: predicate, named: name) }
        catch {
            XCTFail(String(describing: error), file: file, line: line)
            session.disconnect()
        }
    }

    private func waitFor(_ state: SessionController.State, file: StaticString = #filePath, line: UInt = #line) async {
        await milestone("controller processed transition to \(state)", file: file, line: line) { self.session.state == state }
        XCTAssertEqual(session.state, state, file: file, line: line)
    }

    private func submit() async {
        await session.startCapture()
        await session.submitCapture()
        XCTAssertEqual(session.state, .waiting)
    }

    private func response() {
        transport.push(.string(#"{"type":"agent.sentence","index":0,"text":"You said: hello"}"#))
        transport.push(.string(#"{"type":"agent.audio","sequence":0,"sentence":0,"data":"AID/fw=="}"#))
        transport.push(.string(#"{"type":"agent.done","sentences":1,"chunks":1}"#))
    }

    func testPlaybackCompletionAllowsSecondTurnAndGatesRecording() async {
        await setup()
        for turn in 1...2 {
            await submit()
            await session.startCapture()
            XCTAssertEqual(speech.starts, turn)
            response()
            await waitFor(.playing)
            await milestone("EOF finalizer holds playback drain") { self.player.pending != nil }
            XCTAssertEqual(player.buffers.last, Data([0, 128, 255, 127]))
            await session.startCapture()
            XCTAssertEqual(speech.starts, turn)
            player.finish()
            await waitFor(.ready)
        }
        await milestone("last heard report") { self.transport.sent.count == 4 }
        XCTAssertEqual(sentSummary(transport.sent), ["user.text", "user.heard 1", "user.text", "user.heard 1"])
        XCTAssertTrue(logs.isEmpty)
        session.disconnect()
    }

    private func audioFrame(_ sequence: Int, _ data: String = "AID/fw==") -> URLSessionWebSocketTask.Message {
        .string(#"{"type":"agent.audio","sequence":\#(sequence),"sentence":0,"data":"\#(data)"}"#)
    }

    func testPlaybackStartsOnFirstChunkBeforeDoneAndQueuesLaterChunks() async {
        await setup()
        await session.startConversation()
        await session.submitCapture()
        transport.push(.string(#"{"type":"agent.sentence","index":0,"text":"You said: hello"}"#))
        transport.push(audioFrame(0))
        await waitFor(.playing)
        XCTAssertEqual(player.begins, 1)
        XCTAssertEqual(player.buffers, [Data([0, 128, 255, 127])])
        XCTAssertEqual(player.ends, 0, "The reply is not complete yet")
        transport.push(audioFrame(1, "AAA="))
        await milestone("second chunk enqueued") { self.player.buffers.count >= 2 }
        XCTAssertEqual(player.begins, 1, "Later chunks queue on the same stream")
        XCTAssertEqual(player.buffers.last, Data([0, 0]))
        XCTAssertEqual(session.state, .playing)
        XCTAssertEqual(speech.starts, 1, "Microphone stays off while the reply streams")
        transport.push(.string(#"{"type":"agent.done","sentences":1,"chunks":2}"#))
        await milestone("validated EOF waiting for final drain") { self.player.pending != nil }
        XCTAssertEqual(session.state, .playing, "Still playing until the last chunk has played")
        XCTAssertEqual(session.statusText, "Playing reply")
        XCTAssertEqual(speech.starts, 1)
        player.finish()
        await waitFor(.recording)
        XCTAssertEqual(speech.starts, 1, "The overlap capture becomes the turn: no restart")
        XCTAssertTrue(logs.isEmpty)
        session.disconnect()
    }

    func testEndConversationWhileReplyStillStreamingClosesConnection() async {
        await setup()
        await session.startConversation()
        await session.submitCapture()
        transport.push(.string(#"{"type":"agent.sentence","index":0,"text":"x"}"#))
        transport.push(audioFrame(0))
        await waitFor(.playing)
        session.endConversation()
        XCTAssertEqual(session.state, .disconnected, "The server is still sending; the protocol cannot cancel it")
        XCTAssertGreaterThan(player.stops, 0)
        XCTAssertEqual(speech.starts, 1)
    }

    func testInvalidChunkMidStreamStopsPlaybackAndDisconnects() async {
        await setup()
        await submit()
        transport.push(.string(#"{"type":"agent.sentence","index":0,"text":"x"}"#))
        transport.push(audioFrame(0))
        await waitFor(.playing)
        transport.push(audioFrame(5))  // sequence gap
        await waitFor(.disconnected)
        XCTAssertGreaterThan(player.stops, 0)
        XCTAssertEqual(player.buffers.count, 1, "The invalid chunk is never played")
        XCTAssertEqual(logs, ["WebSocket receive or response validation failed"])
    }

    func testDoneWithoutAudioIsInvalid() async {
        await setup()
        await submit()
        transport.push(.string(#"{"type":"agent.sentence","index":0,"text":"x"}"#))
        transport.push(.string(#"{"type":"agent.done","sentences":1,"chunks":0}"#))
        await waitFor(.disconnected)
        XCTAssertEqual(player.begins, 0)
    }

    func testInvalidInputInReadyRecordingWaitingAndPlayingDisconnects() async {
        for state in [SessionController.State.ready, .recording, .waiting, .playing] {
            await setup()
            switch state {
            case .recording: await session.startCapture()
            case .waiting: await submit()
            case .playing:
                await submit()
                response()
                await waitFor(.playing)
            default: break
            }
            transport.push(.string(#"{"type":"agent.done","sentences":1,"chunks":0}"#))
            await waitFor(.disconnected)
            XCTAssertGreaterThan(player.stops, 0)
            XCTAssertNil(transport.pending)
            XCTAssertTrue(logs.allSatisfy { !$0.contains("hello") })
        }
    }

    func testPlaybackErrorDisconnects() async {
        await setup()
        player.fail = true
        await submit()
        response()
        await waitFor(.disconnected)
        XCTAssertEqual(logs, ["Audio playback failed"])
        XCTAssertNil(transport.pending)
    }

    func testDisconnectClearsPartialResponseAndManualReconnectStartsFresh() async {
        await setup()
        await submit()
        transport.push(.string(#"{"type":"agent.sentence","index":0,"text":"old"}"#))
        transport.push(.string(#"{"type":"agent.audio","sequence":0,"sentence":0,"data":"AAA="}"#))
        await milestone("partial response processed and next receive held") { self.transport.queue.isEmpty && self.transport.pending != nil }
        transport.onDisconnect?(.closeCode(1006))
        XCTAssertEqual(session.state, .disconnected)
        XCTAssertFalse(session.isConversationActive)
        XCTAssertEqual(session.error?.phoneText, "The connection to the server failed. Connect again to start a new conversation.")
        XCTAssertTrue(transport.queue.isEmpty)
        XCTAssertGreaterThan(player.stops, 0)
        player.buffers.removeAll()
        await session.connect()
        XCTAssertEqual(transport.sent.count, 1)
        await submit()
        response()
        await waitFor(.playing)
        await milestone("fresh reply awaiting drain") { self.player.pending != nil }
        XCTAssertEqual(player.buffers, [Data([0, 128, 255, 127])])
        session.disconnect()
        await session.connect()
        await milestone("fresh receive registered after reconnect") { self.transport.pending != nil }
        XCTAssertEqual(session.state, .ready)
        XCTAssertEqual(transport.sent.count, 2)
        session.disconnect()
    }

    func testLatePlaybackCompletionCannotCompleteNewTurn() async {
        await setup()
        await submit()
        response()
        await waitFor(.playing)
        await milestone("old playback callback held") { self.player.pending != nil }
        let old = player.pending
        player.pending = nil
        session.disconnect()
        await session.connect()
        await submit()
        let completed = player.completedEnds
        old?.resume()
        await milestone("stale playback completion returned to controller") { self.player.completedEnds > completed }
        XCTAssertEqual(session.state, .waiting)
        session.disconnect()
    }

    func testEndConversationWhileWaitingClosesConnectionBecauseTurnCannotBeCancelled() async {
        await setup()
        await session.startConversation()
        await session.submitCapture()
        XCTAssertEqual(session.state, .waiting)
        session.endConversation()
        XCTAssertEqual(session.state, .disconnected)
        XCTAssertNil(session.error?.phoneText)
        XCTAssertFalse(session.isConversationActive)
        XCTAssertEqual(speech.starts, 1)
    }

    private func beginReply() async {
        await session.startConversation()
        await session.submitCapture()
        transport.push(.string(#"{"type":"agent.sentence","index":0,"text":"x"}"#))
        transport.push(audioFrame(0))
        await milestone("first reply chunk processed") { !self.player.buffers.isEmpty }
        XCTAssertEqual(player.buffers.count, 1)
    }

    func testIndependentlyGatedEOFAndPlaybackAcrossSequentialHandsFreeTurns() async {
        for eofFirst in [false, true] {
            await setup()
            await session.startConversation()
            for turn in 1...3 {
                await session.submitCapture()
                let buffered = expectation(description: "audio delivered before EOF")
                let reading = expectation(description: "receiver waiting while playback is held")
                player.onEnqueue = { [self] in
                    player.onEnqueue = nil
                    buffered.fulfill()
                    transport.onWaiting = { [self] in
                        transport.onWaiting = nil
                        reading.fulfill()
                    }
                }
                transport.push(.string(#"{"type":"agent.sentence","index":0,"text":"x"}"#))
                transport.push(audioFrame(0))
                await fulfillment(of: [buffered, reading], timeout: 2)
                XCTAssertEqual(session.state, .playing)
                XCTAssertEqual(speech.starts, 1)
                XCTAssertEqual(player.begins, turn)
                if !eofFirst {
                    player.finish() // Queue runs dry, but the source EOF gate is closed.
                    XCTAssertNotNil(transport.pending, "Receive-ready barrier: waiting for EOF after early drain")
                    XCTAssertEqual(session.state, .playing)
                    XCTAssertEqual(speech.starts, 1)
                }
                let ending = expectation(description: "validated source EOF")
                player.onEnd = { ending.fulfill() }
                transport.push(.string(#"{"type":"agent.done","sentences":1,"chunks":1}"#))
                await fulfillment(of: [ending], timeout: 2)
                if eofFirst {
                    XCTAssertEqual(speech.starts, 1, "Network completion cannot start the microphone")
                    XCTAssertEqual(session.state, .playing)
                    player.finish()
                }
                await waitFor(.recording)
                player.onEnd = nil
                XCTAssertEqual(session.state, .recording)
                XCTAssertEqual(speech.starts, 1, "The overlap capture is the next turn")
                XCTAssertEqual(player.ends, turn)
                XCTAssertTrue(session.isConversationActive)
            }
            await milestone("last heard report") { self.transport.sent.count == 6 }
            XCTAssertEqual(sentSummary(transport.sent), Array(repeating: ["user.text", "user.heard 1"], count: 3).flatMap { $0 })
            XCTAssertTrue(logs.isEmpty)
            session.disconnect()
        }
    }

    func testInitiallyBufferedAudioIsNotPlayingAndEndDisconnects() async {
        await setup()
        player.holdStart = true
        await beginReply()
        XCTAssertEqual(session.state, .waiting)
        XCTAssertEqual(speech.starts, 1)
        session.endConversation()
        XCTAssertEqual(session.state, .disconnected)
        XCTAssertFalse(session.isConversationActive)
    }

    func testShortReplyStartsAtEOFAndWaitsForActualDrain() async {
        await setup()
        player.holdStart = true
        await beginReply()
        XCTAssertEqual(session.state, .waiting)
        transport.push(.string(#"{"type":"agent.done","sentences":1,"chunks":1}"#))
        await waitFor(.playing)
        XCTAssertEqual(speech.starts, 1)
        player.finish()
        await waitFor(.recording)
        XCTAssertEqual(speech.starts, 1)
        session.disconnect()
    }

    func testUnderrunAcceptsMoreAudioWithoutStartingCaptureOrAnotherPlayer() async {
        await setup()
        await beginReply()
        player.finish()
        transport.push(audioFrame(1))
        await milestone("second chunk after underrun enqueued") { self.player.buffers.count >= 2 }
        XCTAssertEqual(speech.starts, 1)
        XCTAssertEqual(player.begins, 1)
        transport.push(.string(#"{"type":"agent.done","sentences":1,"chunks":2}"#))
        await milestone("underrun reply awaiting drain") { self.player.pending != nil }
        XCTAssertEqual(speech.starts, 1)
        player.finish()
        await waitFor(.recording)
        XCTAssertEqual(speech.starts, 1)
        session.disconnect()
    }

    func testInterruptionBeforeEOFDisconnectsImmediatelyWithoutNextFrame() async {
        await setup()
        await beginReply()
        let failed = player.onFailure
        failed?()
        XCTAssertEqual(session.state, .disconnected)
        XCTAssertEqual(session.error?.phoneText, "Audio playback failed.")
        XCTAssertFalse(session.isConversationActive)
        XCTAssertGreaterThan(player.stops, 0)
        XCTAssertEqual(speech.starts, 1)
        failed?()
        XCTAssertEqual(logs, ["Audio playback failed"], "Failure is scoped to the invalidated reply")
    }

    func testLateCallbacksAfterEndCannotCorruptNewReplyOnSameConnection() async {
        await setup()
        await beginReply()
        transport.push(.string(#"{"type":"agent.done","sentences":1,"chunks":1}"#))
        await milestone("stale playback completion retained") { self.player.pending != nil }
        let oldStarted = player.onStarted
        let oldFailure = player.onFailure
        let oldCompletion = player.pending
        player.pending = nil // Deliberately retain a callback that ignores cancellation.
        session.endConversation()
        XCTAssertEqual(session.state, .ready)
        XCTAssertEqual(transport.disconnects, 0)
        XCTAssertGreaterThan(player.stops, 0)
        XCTAssertEqual(speech.starts, 1)
        await session.startConversation()
        await session.submitCapture()
        oldStarted?()
        oldFailure?()
        let completed = player.completedEnds
        oldCompletion?.resume()
        await milestone("retained completion processed after End") { self.player.completedEnds > completed }
        await milestone("new receiver waiting after stale completion") { self.transport.pending != nil }
        XCTAssertEqual(session.state, .waiting)
        XCTAssertNil(session.error?.phoneText)
        XCTAssertEqual(speech.starts, 2)
        response()
        await waitFor(.playing)
        await milestone("new same-connection reply awaiting drain") { self.player.pending != nil }
        player.finish()
        await waitFor(.recording)
        XCTAssertEqual(speech.starts, 2)
        session.disconnect()
    }

    func testEndAfterValidatedEOFBeforeFinalizerRunsDoesNotCallStoppedPlayer() async {
        await setup()
        await beginReply()
        let ended = expectation(description: "End before queued EOF finalizer")
        transport.onReceive = { [self] in
            transport.onReceive = nil
            session.endConversation()
            ended.fulfill()
        }
        transport.push(.string(#"{"type":"agent.done","sentences":1,"chunks":1}"#))
        await fulfillment(of: [ended], timeout: 2)
        XCTAssertEqual(session.state, .ready)
        await session.startConversation()
        await session.submitCapture()
        response()
        await waitFor(.playing)
        await milestone("only new reply finalizer awaiting drain") { self.player.pending != nil }
        XCTAssertEqual(player.ends, 1, "Only the new reply may call endStream")
        player.finish()
        await waitFor(.recording)
        XCTAssertEqual(speech.starts, 2)
        session.disconnect()
    }

    func testInterruptionAfterEOFStopsPendingPlaybackAndCannotRestartCapture() async {
        await setup()
        await beginReply()
        transport.push(.string(#"{"type":"agent.done","sentences":1,"chunks":1}"#))
        await milestone("EOF playback pending before interruption") { self.player.pending != nil }
        player.onFailure?()
        await waitFor(.disconnected)
        XCTAssertFalse(session.isConversationActive)
        XCTAssertEqual(session.error?.phoneText, "Audio playback failed.")
        XCTAssertEqual(speech.starts, 1)
        XCTAssertNil(player.pending)
    }

    func testOldReceiveCannotStartAudioOnReconnectedConversation() async {
        await setup()
        await beginReply()
        await milestone("old receive callback held") { self.transport.pending != nil }
        let oldRead = transport.pending
        transport.pending = nil
        session.disconnect()
        await session.connect()
        await session.startConversation()
        await session.submitCapture()
        let returned = transport.completedReceives
        oldRead?.resume(returning: audioFrame(1))
        await milestone("stale receive returned to invalidated controller") { self.transport.completedReceives > returned }
        await milestone("reconnected receiver waiting") { self.transport.pending != nil }
        XCTAssertEqual(session.state, .waiting)
        XCTAssertEqual(player.begins, 1)
        response()
        await waitFor(.playing)
        await milestone("reconnected reply awaiting drain") { self.player.pending != nil }
        XCTAssertEqual(player.begins, 2)
        session.disconnect()
    }

    func testBackgroundDisconnectInvalidatesPlayerAndConnectionCallbacks() async {
        await setup()
        await beginReply()
        let oldStarted = player.onStarted
        let oldFailure = player.onFailure
        let oldDisconnect = transport.onDisconnect
        session.disconnect() // ContentView's background action.
        XCTAssertFalse(session.isConversationActive)
        XCTAssertGreaterThan(player.stops, 0)
        await session.connect()
        await session.startConversation()
        oldStarted?()
        oldFailure?()
        oldDisconnect?(.closeCode(1006))
        XCTAssertEqual(session.state, .recording)
        XCTAssertEqual(speech.starts, 2)
        XCTAssertNil(session.error?.phoneText)
        session.disconnect()
    }

    func testReceiveFailureDisconnectsWithoutAutomaticReconnect() async {
        await setup()
        await milestone("receive held before network failure") { self.transport.pending != nil }
        let pending = transport.pending
        transport.pending = nil
        pending?.resume(throwing: URLError(.networkConnectionLost))
        await waitFor(.disconnected)
        XCTAssertEqual(transport.connects, 1)
        XCTAssertTrue(transport.queue.isEmpty)
    }

    // MARK: Call

    func testCallEndedWhilePlayingEndsConversation() async {
        // The reply is still arriving: the connection closes.
        await setup()
        await session.startConversation()
        await session.submitCapture()
        transport.push(.string(#"{"type":"agent.sentence","index":0,"text":"x"}"#))
        transport.push(audioFrame(0))
        await waitFor(.playing)
        call.endFromSystem()
        XCTAssertFalse(session.isConversationActive)
        XCTAssertEqual(session.state, .disconnected)
        XCTAssertTrue(call.ends.isEmpty)

        // The whole reply has arrived: the connection stays open.
        await setup()
        await session.startConversation()
        await session.submitCapture()
        response()
        await milestone("EOF waiting for final drain") { self.player.pending != nil }
        XCTAssertEqual(session.state, .playing)
        call.endFromSystem()
        XCTAssertFalse(session.isConversationActive)
        XCTAssertEqual(session.state, .ready)
        XCTAssertEqual(transport.disconnects, 0)
        XCTAssertEqual(speech.starts, 1)
    }

    func testMuteDuringReplyLetsItFinishWithoutListening() async {
        await setup()
        await session.startConversation()
        await session.submitCapture()
        call.setMuted(true)
        XCTAssertEqual(session.state, .waiting)
        response()
        await waitFor(.playing)
        await milestone("EOF waiting for final drain") { self.player.pending != nil }
        player.finish()
        await waitFor(.ready)
        XCTAssertEqual(speech.starts, 1)
        XCTAssertTrue(session.isConversationActive)
        XCTAssertEqual(session.statusText, "Muted")
        XCTAssertEqual(transport.disconnects, 0)
        call.setMuted(false)
        await waitFor(.recording)
        XCTAssertEqual(speech.starts, 2)
        await milestone("heard report") { self.transport.sent.count == 2 }
        XCTAssertEqual(sentSummary(transport.sent), ["user.text", "user.heard 1"])
        session.disconnect()
    }

    func testUnmuteDuringReplyResumesListeningAfterIt() async {
        await setup()
        await session.startConversation()
        await session.submitCapture()
        response()
        await waitFor(.playing)
        await milestone("EOF waiting for final drain") { self.player.pending != nil }
        call.setMuted(true)
        XCTAssertTrue(session.isMuted)
        call.setMuted(false)
        XCTAssertFalse(session.isMuted)
        await Task.yield()
        XCTAssertEqual(session.state, .playing)
        XCTAssertEqual(speech.starts, 1)
        player.finish()
        await waitFor(.recording)
        XCTAssertEqual(speech.starts, 1)
        session.disconnect()
    }

    func testReceiveAndPlaybackFailuresEndCallAsFailed() async {
        await setup()
        await session.startConversation()
        await session.submitCapture()
        transport.push(.string("{"))
        await waitFor(.disconnected)
        XCTAssertEqual(call.ends, [FakeCall.End(id: call.id(0), failed: true)])

        await setup()
        player.fail = true
        await session.startConversation()
        await session.submitCapture()
        response()
        await waitFor(.disconnected)
        XCTAssertEqual(logs.last, "Audio playback failed")
        XCTAssertEqual(call.ends, [FakeCall.End(id: call.id(0), failed: true)])
    }
}

@MainActor
private final class ResponseTransport: ConversationTransport {
    let events: AsyncTestGate
    init(events: AsyncTestGate) { self.events = events }
    var onDisconnect: ((DisconnectReason) -> Void)?
    var pending: CheckedContinuation<URLSessionWebSocketTask.Message, Error>?
    var queue: [URLSessionWebSocketTask.Message] = []
    var sent: [String] = []
    var connects = 0
    var disconnects = 0
    var onReceive: (() -> Void)?
    var onWaiting: (() -> Void)?
    var completedReceives = 0
    func connect(to url: URL) async throws { connects += 1 }
    func send(text: String) async throws {
        // The news opt-in on each connection is covered by NewsTests.
        if text == #"{"type":"news.ready"}"# { return }
        sent.append(text)
        events.signal()
    }
    func receive() async throws -> URLSessionWebSocketTask.Message {
        defer { completedReceives += 1; events.signal() }
        try Task.checkCancellation()
        onReceive?()
        if !queue.isEmpty { return queue.removeFirst() }
        return try await withCheckedThrowingContinuation {
            pending = $0
            events.signal()
            onWaiting?()
        }
    }
    func push(_ message: URLSessionWebSocketTask.Message) {
        if let pending {
            self.pending = nil
            pending.resume(returning: message)
        } else { queue.append(message) }
    }
    func disconnect() {
        disconnects += 1
        queue.removeAll()
        let pending = pending
        self.pending = nil
        pending?.resume(throwing: CancellationError())
        events.signal()
    }
}

@MainActor
private final class ResponsePlayer: ConversationPlayer {
    func open() throws {}
    func close() {}
    let events: AsyncTestGate
    init(events: AsyncTestGate) { self.events = events }
    var pending: CheckedContinuation<Void, Error>?
    /// Every chunk enqueued, in order.
    var buffers: [Data] = []
    var begins = 0
    var ends = 0
    var stops = 0
    var fail = false
    var holdStart = false
    var drained = false
    var completedEnds = 0
    var onStarted: (() -> Void)?
    var onFailure: (() -> Void)?
    var onEnqueue: (() -> Void)?
    var onEnd: (() -> Void)?
    func beginStream(onStarted: @escaping () -> Void, onFailure: @escaping () -> Void,
                     onRouteChange: @escaping () -> Void) throws {
        begins += 1
        drained = false
        self.onStarted = onStarted
        self.onFailure = onFailure
    }
    var sentencesStarted = 0
    func enqueue(pcm: Data, sentence: Int) throws {
        buffers.append(pcm)
        if fail { throw ResponseError.invalid }
        drained = false
        if !holdStart { onStarted?() }
        onEnqueue?()
        events.signal()
    }
    func endStream() async throws {
        defer { completedEnds += 1; events.signal() }
        ends += 1
        onStarted?()
        onEnd?()
        if drained { return }
        try await withCheckedThrowingContinuation {
            pending = $0
            events.signal()
        }
    }
    func finish() {
        drained = true
        let pending = pending
        self.pending = nil
        pending?.resume()
    }
    func stop() {
        stops += 1
        let pending = pending
        self.pending = nil
        pending?.resume(throwing: CancellationError())
        events.signal()
    }
}

@MainActor
private final class ResponseSpeech: SpeechCapture {
    let events: AsyncTestGate
    init(events: AsyncTestGate) { self.events = events }
    var starts = 0
    /// Log-only captures started while a reply plays; `starts` counts listening turns.
    var overlapStarts = 0
    var isReplyPlaying: () -> Bool = { false }
    var onStart: (() -> Void)?
    func start(onSpeech: @escaping () -> Void, onVoiceActivity: @escaping () -> Void, onFailure: @escaping () -> Void) async throws {
        if isReplyPlaying() { overlapStarts += 1 } else { starts += 1 }
        onStart?()
        events.signal()
    }
    func finish() async throws -> String { "hello" }
    func cancel() {}
}

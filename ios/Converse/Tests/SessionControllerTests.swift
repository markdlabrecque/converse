import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import ConverseCore

@MainActor
final class SessionControllerTests: XCTestCase {
    private var defaults: UserDefaults!
    private var defaultsName: String!
    private var transport: FakeTransport!
    private var speech: FakeSpeech!
    private var timer: FakeTimer!
    private var silence: FakeTimer!
    private var retry: FakeTimer!
    private var window: FakeTimer!
    private var connectTimer: FakeTimer!
    private var speaker: FakeSpeaker!
    private var tones: FakeTones!
    private var player: FakePlayer!
    private var call: FakeCall!
    private var session: SessionController!
    private var logs: [String] = []
    private var notices: [String] = []
    private var clock = Date(timeIntervalSince1970: 1_000)

    private func makeSession() {
        defaultsName = "ConverseTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: defaultsName)!
        transport = FakeTransport()
        speech = FakeSpeech()
        timer = FakeTimer()
        silence = FakeTimer()
        retry = FakeTimer()
        window = FakeTimer()
        connectTimer = FakeTimer()
        speaker = FakeSpeaker()
        tones = FakeTones()
        player = FakePlayer()
        call = FakeCall()
        session = SessionController(defaults: defaults, transport: transport, recognition: speech,
                                    timer: timer, silenceTimer: silence, player: player, call: call,
                                    retryTimer: retry, windowTimer: window, connectTimer: connectTimer,
                                    speaker: speaker, tones: tones,
                                    log: { [weak self] level, message in if level == .error { self?.logs.append(message) } else { self?.notices.append(message) } },
                                    now: { [weak self] in self?.clock ?? Date() })
        addTeardownBlock { [session, speech, transport, call, defaultsName] in
            await MainActor.run {
                session?.disconnect()
                call?.pendingStart?.resume()
                call?.pendingStart = nil
                transport?.pendingConnect?.resume()
                transport?.pendingConnect = nil
                speech?.pendingStart?.resume()
                speech?.pendingStart = nil
                speech?.pendingFinish?.resume(returning: "")
                speech?.pendingFinish = nil
                transport?.onConnectHeld = nil
            }
            UserDefaults(suiteName: defaultsName!)?.removePersistentDomain(forName: defaultsName!)
        }
    }

    private func connect() async {
        session.serverURL = "ws://100.100.100.100:8080/conversation"
        await session.connect()
        XCTAssertEqual(session.state, .ready)
    }

    // MARK: Phone identifier and full history

    func testPhoneIdentifierIsAUUIDAndSurvivesRelaunch() {
        makeSession()
        let id = session.phoneIdentifier
        XCTAssertNotNil(UUID(uuidString: id))
        XCTAssertEqual(session.phoneIdentifier, id)
        let reloaded = SessionController(defaults: defaults, transport: FakeTransport(),
                                         recognition: FakeSpeech(), timer: FakeTimer(),
                                         silenceTimer: FakeTimer(), player: FakePlayer(),
                                         call: FakeCall(), retryTimer: FakeTimer(),
                                         windowTimer: FakeTimer(), connectTimer: FakeTimer(),
                                         speaker: FakeSpeaker(), tones: FakeTones())
        XCTAssertEqual(reloaded.phoneIdentifier, id)
    }

    func testConnectAndReconnectCarryThePhoneIdentifierAlongsideOtherQueryItems() async {
        makeSession()
        session.serverURL = "ws://100.100.100.100:8080/conversation?token=abc"
        await session.connect()
        await session.startConversation()
        let expected = "ws://100.100.100.100:8080/conversation?token=abc&phone=\(session.phoneIdentifier)"
        XCTAssertEqual(transport.url?.absoluteString, expected)
        await dropConnection()
        await fireRetry()
        XCTAssertEqual(transport.connects, 2)
        XCTAssertEqual(transport.url?.absoluteString, expected)
    }

    func testPickedChoiceRidesTheURLAcrossReconnectsAndEndsWithTheConversation() async throws {
        makeSession()
        session.serverURL = "ws://100.100.100.100:8080/conversation?token=abc&choice=old"
        let base = "ws://100.100.100.100:8080/conversation?token=abc&phone=\(session.phoneIdentifier)"
        let list = StartChoices(json: Data(#"{"choices":[{"id":"c1","label":"Converse"}],"omitted":0}"#.utf8))
        session.showChoices(list)
        XCTAssertEqual(session.startChoices, list)
        session.pick("c1")
        try await acceptedStart().value
        XCTAssertTrue(session.isConversationActive)
        XCTAssertEqual(transport.url?.absoluteString, base + "&choice=c1")
        await dropConnection()
        await fireRetry()
        XCTAssertEqual(transport.connects, 2)
        XCTAssertEqual(transport.url?.absoluteString, base + "&choice=c1", "A reconnect keeps the choice")
        XCTAssertEqual(session.choice, "c1")

        session.endConversation()
        XCTAssertNil(session.choice)
        XCTAssertEqual(session.state, .ready)
        try await acceptedStart().value
        XCTAssertEqual(transport.connects, 3, "The idle connection carried the old choice")
        XCTAssertEqual(transport.url?.absoluteString, base)
        XCTAssertTrue(session.isConversationActive)

        session.endConversation()
        try await acceptedStart().value
        XCTAssertEqual(transport.connects, 3, "Same choice: the idle connection is reused")
        XCTAssertTrue(session.isConversationActive)
    }

    func testPickingAfterConnectReplacesTheIdleConnectionAtStart() async throws {
        makeSession()
        await connect()
        session.pick("a+b&c")
        try await acceptedStart().value
        XCTAssertEqual(transport.connects, 2)
        XCTAssertEqual(transport.url?.absoluteString,
                       "ws://100.100.100.100:8080/conversation?phone=\(session.phoneIdentifier)&choice=a%2Bb%26c")
        XCTAssertTrue(session.isConversationActive)
    }

    func testHistoryFullSpeaksThePhraseAndEndsFailedWithoutReconnecting() async throws {
        makeSession()
        await startActive()
        let id = call.id(0)
        await session.submitCapture()
        transport.frames = [.string(#"{"type":"history.full"}"#)]
        try await waitUntil("history full") { self.session.error == .historyFull }
        await settle()
        XCTAssertEqual(speaker.phrases, [.historyFull])
        XCTAssertEqual(FixedPhrase.historyFull.rawValue, "Conversation history is full")
        XCTAssertEqual(session.state, .disconnected)
        XCTAssertFalse(session.isConversationActive)
        XCTAssertNil(retry.action)
        XCTAssertFalse(speaker.phrases.contains(.reconnecting))
        XCTAssertTrue(call.ends.isEmpty)
        speaker.finishSpeaking()
        XCTAssertEqual(call.ends, [.init(id: id, failed: true)])
        speaker.finishSpeaking()
        window.fire()
        await settle()
        XCTAssertEqual(call.ends.count, 1)
        XCTAssertEqual(transport.connects, 1)
        XCTAssertEqual(speech.starts, 1)
    }

    func testEndConversationDuringHistoryFullPlaybackSendsNoReport() async throws {
        makeSession()
        await startActive()
        player.holdEnd = true
        try await startReply(done: true)
        player.onStarted?()
        player.sentencesStarted = 1
        transport.frames.append(.string(#"{"type":"history.full"}"#))
        try await waitUntil("history.full read") { self.transport.onDisconnect == nil }
        session.endConversation()
        await settle()
        XCTAssertEqual(sentSummary(transport.sent), ["user.text"])
    }

    func testHistoryFullAfterDoneLetsTheReplyPlayThenEndsWithoutReconnecting() async throws {
        makeSession()
        await startActive()
        let id = call.id(0)
        player.holdEnd = true
        try await startReply(done: true)
        player.onStarted?()
        transport.frames.append(.string(#"{"type":"history.full"}"#))
        try await waitUntil("history.full read") { self.transport.onDisconnect == nil }
        await settle()
        let stops = player.stops
        XCTAssertEqual(stops, 0, "The reply keeps playing")
        XCTAssertEqual(speaker.phrases, [])
        XCTAssertEqual(session.state, .playing)
        player.drain()
        try await waitUntil("history full") { self.session.error == .historyFull }
        await settle()
        XCTAssertEqual(speaker.phrases, [.historyFull])
        XCTAssertEqual(session.state, .disconnected)
        XCTAssertFalse(session.isConversationActive)
        XCTAssertNil(retry.action)
        XCTAssertFalse(speaker.phrases.contains(.reconnecting))
        speaker.finishSpeaking()
        XCTAssertEqual(call.ends, [.init(id: id, failed: true)])
        XCTAssertEqual(transport.connects, 1)
        XCTAssertEqual(transport.sent.count, 1)
    }

    func testHistoryFullPhraseLimitStillEndsTheCall() async throws {
        makeSession()
        await startActive()
        let id = call.id(0)
        await session.submitCapture()
        transport.frames = [.string(#"{"type":"history.full"}"#)]
        try await waitUntil("history full") { self.session.error == .historyFull }
        await settle()
        window.fire()
        await settle()
        XCTAssertEqual(call.ends, [.init(id: id, failed: true)])
    }

    func testMidReplySpeechFailureSaysReplyWasCutShortAndEndsFailed() async throws {
        makeSession()
        await startActive()
        let id = call.id(0)
        try await startReply()
        transport.frames.append(.string(#"{"type":"agent.failed"}"#))
        try await waitUntil("reply cut short") { self.session.error == .replyCutShort }
        await settle()
        XCTAssertEqual(speaker.phrases, [.replyCutShort])
        XCTAssertEqual(FixedPhrase.replyCutShort.rawValue, "The reply was cut short")
        XCTAssertEqual(session.state, .disconnected)
        XCTAssertFalse(session.isConversationActive)
        XCTAssertNil(retry.action)
        XCTAssertFalse(speaker.phrases.contains(.reconnecting))
        XCTAssertGreaterThan(player.stops, 0, "Queued audio stops before the phrase")
        XCTAssertTrue(call.ends.isEmpty)
        speaker.finishSpeaking()
        XCTAssertEqual(call.ends, [.init(id: id, failed: true)])
        window.fire()
        await settle()
        XCTAssertEqual(call.ends.count, 1)
        XCTAssertEqual(transport.connects, 1)
    }

    func testURLPersistsAndDefaultIsExample() async {
        makeSession()
        XCTAssertEqual(session.serverURL, SessionController.exampleURL)
        session.serverURL = "ws://100.1.2.3:8080/conversation"
        let reloaded = SessionController(defaults: defaults, transport: FakeTransport(),
                                         recognition: FakeSpeech(), timer: FakeTimer(),
                                         silenceTimer: FakeTimer(), player: FakePlayer(),
                                         call: FakeCall(), retryTimer: FakeTimer(),
                                         windowTimer: FakeTimer(), connectTimer: FakeTimer(),
                                         speaker: FakeSpeaker(), tones: FakeTones())
        XCTAssertEqual(reloaded.serverURL, session.serverURL)
        XCTAssertEqual(defaults.persistentDomain(forName: defaultsName) as? [String: String],
                       [SessionController.urlDefaultsKey: session.serverURL])
    }

    func testConnectDisconnectAndDuplicateConnect() async {
        makeSession()
        await connect()
        XCTAssertEqual(speech.starts, 0)
        XCTAssertFalse(session.isConversationActive)
        await session.connect()
        XCTAssertEqual(transport.connects, 1)
        XCTAssertEqual(transport.url?.absoluteString, session.serverURL + "?phone=" + session.phoneIdentifier)
        session.disconnect()
        XCTAssertEqual(session.state, .disconnected)
        XCTAssertEqual(transport.disconnects, 1)
        XCTAssertEqual(player.stops, 1)
    }

    func testInvalidURLsNeverConnect() async {
        makeSession()
        for value in [SessionController.exampleURL, "", "https://example.com", "ws:///", "ws://user:secret@host/a", "ws://host/a#fragment"] {
            session.serverURL = value
            await session.connect()
            XCTAssertEqual(session.state, .disconnected, value)
        }
        XCTAssertEqual(transport.connects, 0)
    }

    func testCaptureOnlyInReadyAndWaitingGatesRecording() async {
        makeSession()
        await session.startCapture()
        XCTAssertEqual(speech.starts, 0)
        await connect()
        await session.startCapture()
        await session.startCapture()
        XCTAssertEqual(speech.starts, 1)
        XCTAssertEqual(session.state, .recording)
        await session.submitCapture()
        XCTAssertEqual(session.state, .waiting)
        await session.startCapture()
        XCTAssertEqual(speech.starts, 1)
    }

    func testTrimmedFinalTranscriptIsJSONTextFrame() async throws {
        makeSession()
        await connect()
        speech.text = " \nHello \"world\" 👋\n "
        await session.startCapture()
        await session.submitCapture()
        XCTAssertEqual(session.state, .waiting)
        let frame = try XCTUnwrap(transport.sent.first)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(frame.utf8)) as? [String: String])
        XCTAssertEqual(json, ["type": "user.text", "text": "Hello \"world\" 👋"])
        XCTAssertLessThanOrEqual(frame.utf8.count, 32768)
        XCTAssertTrue(logs.isEmpty)
        XCTAssertEqual(defaults.persistentDomain(forName: defaultsName) as? [String: String],
                       [SessionController.urlDefaultsKey: session.serverURL,
                        SessionController.phoneIdentifierDefaultsKey: session.phoneIdentifier])
    }

    func testEmptyResultsReturnToReadyWithoutSending() async {
        makeSession()
        await connect()
        for value in ["", " \n\t "] {
            speech.text = value
            await session.startCapture()
            await session.submitCapture()
            XCTAssertEqual(session.state, .ready)
        }
        XCTAssertTrue(transport.sent.isEmpty)
    }

    func testUTF8LimitAndEscapedFrameLimit() async {
        makeSession()
        await connect()
        let atLimit = String(repeating: "👋", count: 4096) // Four UTF-8 bytes each.
        let rejected = [
            (String(repeating: "x", count: 16385), "Recognized text exceeds 16384 UTF-8 bytes"),
            (atLimit + "x", "Recognized text exceeds 16384 UTF-8 bytes"),
            // 8192 UTF-8 bytes, but each control character expands to six JSON bytes.
            (String(repeating: "\u{01}", count: 8192), "Outgoing frame exceeds 32768 UTF-8 bytes"),
        ]
        for (text, diagnostic) in rejected {
            speech.text = text
            await session.startCapture()
            await session.submitCapture()
            XCTAssertEqual(session.state, .ready)
            XCTAssertTrue(transport.sent.isEmpty)
            XCTAssertEqual(session.error?.phoneText, "That was too long to send. Try a shorter turn.")
            XCTAssertEqual(logs.last, diagnostic)
        }
        speech.text = atLimit
        await session.startCapture()
        await session.submitCapture()
        XCTAssertEqual(session.state, .waiting)
        XCTAssertEqual(transport.sent.count, 1)
    }

    func testTimeoutSubmitsOnce() async {
        makeSession()
        await connect()
        await session.startCapture()
        XCTAssertEqual(timer.seconds, 300)
        speech.onSpeech?()
        let sent = expectation(description: "Timeout sends a frame")
        transport.onSend = { sent.fulfill() }
        timer.fire()
        await fulfillment(of: [sent], timeout: 2)
        XCTAssertEqual(transport.sent.count, 1)
        XCTAssertEqual(session.state, .waiting)
        await session.submitCapture()
        XCTAssertEqual(transport.sent.count, 1)
    }

    func testDisconnectDiscardsCaptureAndCancelsTimer() async {
        makeSession()
        await connect()
        await session.startCapture()
        session.disconnect()
        XCTAssertEqual(speech.cancels, 1)
        XCTAssertNil(timer.action)
        XCTAssertEqual(player.stops, 1)
        await session.submitCapture()
        XCTAssertTrue(transport.sent.isEmpty)
        await connect()
        XCTAssertEqual(session.state, .ready)
    }

    func testRemoteDisconnectCleansUp() async {
        makeSession()
        await connect()
        await session.startCapture()
        transport.onDisconnect?(.closeCode(1006))
        XCTAssertEqual(session.state, .disconnected)
        XCTAssertEqual(session.error?.phoneText, "The connection to the server failed. Connect again to start a new conversation.")
        XCTAssertEqual(speech.cancels, 1)
        XCTAssertNil(timer.action)
    }

    func testRemoteCloseRecoveryAndStaleCallback() async {
        makeSession()
        await connect()
        let oldClose = transport.onDisconnect
        oldClose?(.closeCode(1006))
        XCTAssertFalse(session.isConversationActive)
        XCTAssertEqual(session.state, .disconnected)
        await session.startConversation()
        XCTAssertEqual(speech.starts, 0)
        await connect()
        XCTAssertNil(session.error?.phoneText)
        XCTAssertFalse(session.isConversationActive)
        oldClose?(.closeCode(1006))
        XCTAssertEqual(session.state, .ready)
        XCTAssertNil(session.error?.phoneText)
        await session.startConversation()
        XCTAssertEqual(session.state, .recording)
        XCTAssertEqual(speech.starts, 1)
    }

    func testIntentionalDisconnectIgnoresLateCloseAndPreservesRecognitionError() async {
        makeSession()
        await connect()
        speech.startError = TestError.failed
        await session.startConversation()
        let specific = session.error?.phoneText
        XCTAssertNotNil(specific)
        let oldClose = transport.onDisconnect
        oldClose?(.closeCode(1006))
        XCTAssertEqual(session.error?.phoneText, specific)
        await connect()
        let intentionalClose = transport.onDisconnect
        session.disconnect()
        intentionalClose?(.closeCode(1006))
        XCTAssertNil(session.error?.phoneText)
        XCTAssertEqual(session.state, .disconnected)
    }

    func testPermissionAndRecognitionErrorsReturnToReadyWithoutTextLogs() async {
        makeSession()
        await connect()
        speech.startError = TestError.failed
        await session.startCapture()
        XCTAssertEqual(session.state, .ready)
        speech.startError = nil
        await session.startCapture()
        speech.onFailure?()
        XCTAssertEqual(session.state, .ready)
        speech.finishError = TestError.failed
        await session.startCapture()
        await session.submitCapture()
        XCTAssertEqual(session.state, .ready)
        XCTAssertTrue(transport.sent.isEmpty)
        XCTAssertEqual(logs, Array(repeating: "Speech permission or recognition failed", count: 3))
    }

    func testConnectAndSendErrorsDisconnect() async {
        makeSession()
        session.serverURL = "ws://localhost:8080/conversation"
        transport.connectError = TestError.failed
        await session.connect()
        XCTAssertEqual(session.state, .disconnected)
        XCTAssertEqual(session.error?.phoneText, "Could not connect to the server.")
        transport.connectError = nil
        await connect()
        transport.sendError = TestError.failed
        await session.startCapture()
        await session.submitCapture()
        XCTAssertEqual(session.state, .disconnected)
        XCTAssertEqual(session.error?.phoneText, "Sending to the server failed.")
    }

    func testRemoteCloseDuringConnectRetainsConnectFailure() async throws {
        makeSession()
        session.serverURL = "ws://localhost:8080/conversation"
        transport.holdConnect = true
        let held = expectation(description: "connect held")
        transport.onConnectHeld = { held.fulfill() }
        let connecting = AsyncTestGate.Operation { await self.session.connect() }
        defer { connecting.cancel() }
        await fulfillment(of: [held], timeout: 2)
        transport.onDisconnect?(.closeCode(1006))
        XCTAssertEqual(session.state, .disconnected)
        XCTAssertEqual(session.error?.phoneText, "Could not connect to the server.")
        transport.pendingConnect?.resume()
        transport.pendingConnect = nil
        try await connecting.join(named: "closed connect returned")
        XCTAssertEqual(session.state, .disconnected)
    }

    func testDisconnectDuringConnectIgnoresLateSuccess() async throws {
        makeSession()
        session.serverURL = "ws://localhost:8080/conversation"
        transport.holdConnect = true
        let held = expectation(description: "transport connect callback is held")
        transport.onConnectHeld = { held.fulfill() }
        let connecting = AsyncTestGate.Operation { await self.session.connect() }
        defer { connecting.cancel() }
        guard await XCTWaiter.fulfillment(of: [held], timeout: 2) == .completed else {
            XCTFail("Timed out waiting for transport connect callback to be held")
            connecting.cancel()
            session.disconnect()
            transport.pendingConnect?.resume()
            transport.pendingConnect = nil
            return
        }
        XCTAssertEqual(session.state, .connecting)
        await session.startCapture()
        XCTAssertEqual(speech.starts, 0)
        let oldClose = transport.onDisconnect
        session.disconnect()
        oldClose?(.closeCode(1006))
        XCTAssertNil(session.error?.phoneText)
        transport.pendingConnect?.resume()
        transport.pendingConnect = nil
        try await connecting.join(named: "stale connect returned")
        XCTAssertEqual(session.state, .disconnected)
    }

    func testDisconnectDuringPermissionRequestIgnoresLateStart() async throws {
        makeSession()
        await connect()
        speech.holdStart = true
        let starting = AsyncTestGate.Operation { await self.session.startCapture() }
        defer { starting.cancel() }
        try await speech.events.wait(until: { self.speech.pendingStart != nil }, named: "speech start callback held")
        await session.submitCapture()
        XCTAssertTrue(transport.sent.isEmpty)
        session.disconnect()
        speech.pendingStart?.resume()
        speech.pendingStart = nil
        try await starting.join(named: "stale permission start returned")
        XCTAssertEqual(session.state, .disconnected)
        XCTAssertNil(timer.action)
    }

    func testDisconnectDuringFinalizationDoesNotSendLateTranscript() async throws {
        makeSession()
        await connect()
        await session.startCapture()
        speech.holdFinish = true
        let submitting = AsyncTestGate.Operation { await self.session.submitCapture() }
        defer { submitting.cancel() }
        try await speech.events.wait(until: { self.speech.pendingFinish != nil }, named: "speech finish callback held")
        await session.submitCapture()
        session.disconnect()
        await connect()
        speech.pendingFinish?.resume(returning: "discard me")
        speech.pendingFinish = nil
        try await submitting.join(named: "stale finalization returned after reconnect")
        XCTAssertEqual(session.state, .ready)
        XCTAssertTrue(transport.sent.isEmpty)
    }

    func testStaleTimerCannotSubmitNewCapture() async {
        makeSession()
        await connect()
        await session.startCapture()
        let oldTimeout = timer.action
        session.disconnect()
        await connect()
        await session.startCapture()
        oldTimeout?()
        // Let the timeout task run before checking the new capture.
        await Task.yield()
        await Task.yield()
        XCTAssertEqual(session.state, .recording)
        XCTAssertTrue(transport.sent.isEmpty)
    }

    func testStaleRecognitionFailureCannotEndNewCapture() async {
        makeSession()
        await connect()
        await session.startCapture()
        let oldFailure = speech.onFailure
        session.disconnect()
        await connect()
        await session.startCapture()
        oldFailure?()
        XCTAssertEqual(session.state, .recording)
    }

    // MARK: Explicit Start (button and shortcut)

    func testExplicitStartConnectsSavedURLThenListensOnce() async throws {
        makeSession()
        session.serverURL = "ws://localhost:8080/conversation"
        transport.holdConnect = true
        let held = expectation(description: "Start is connecting")
        transport.onConnectHeld = { held.fulfill() }
        let start = try await acceptedStart()
        await fulfillment(of: [held], timeout: 2)
        XCTAssertEqual(session.state, .connecting)
        XCTAssertEqual(transport.url?.absoluteString, defaults.string(forKey: SessionController.urlDefaultsKey)! + "?phone=" + session.phoneIdentifier)
        XCTAssertEqual(speech.starts, 0)
        guard case .alreadyInProgress = await requestStart() else { return XCTFail("Duplicate Start was accepted") }
        transport.pendingConnect?.resume()
        transport.pendingConnect = nil
        await start.value
        XCTAssertEqual(session.state, .recording)
        XCTAssertTrue(session.isConversationActive)
        XCTAssertEqual(transport.connects, 1)
        XCTAssertEqual(speech.starts, 1)
        guard case .alreadyInProgress = await requestStart() else { return XCTFail("Active conversation was replaced") }
        XCTAssertEqual(speech.starts, 1)
    }

    func testStartDuringConnectOnlyHandshakeIsNotAccepted() async throws {
        makeSession()
        session.serverURL = "ws://localhost:8080/conversation"
        transport.holdConnect = true
        let held = expectation(description: "Connect-only handshake held")
        transport.onConnectHeld = { held.fulfill() }
        let connecting = AsyncTestGate.Operation { await self.session.connect() }
        await fulfillment(of: [held], timeout: 2)
        guard case .connectionInProgress = await requestStart() else {
            return XCTFail("A Connect-only handshake must not be reported as an accepted Start")
        }
        transport.pendingConnect?.resume()
        transport.pendingConnect = nil
        try await connecting.join(named: "Connect-only handshake completed")
        XCTAssertEqual(session.state, .ready)
        XCTAssertEqual(speech.starts, 0)
        let retry = try await acceptedStart()
        await retry.value
        XCTAssertEqual(transport.connects, 1)
        XCTAssertEqual(speech.starts, 1)
    }

    func testExplicitStartReusesReadyConnection() async throws {
        makeSession()
        await connect()
        XCTAssertEqual(speech.starts, 0, "Connect alone must not start capture")
        let start = try await acceptedStart()
        await start.value
        XCTAssertEqual(transport.connects, 1)
        XCTAssertEqual(speech.starts, 1)
        XCTAssertEqual(session.state, .recording)
    }

    func testExplicitStartFailuresRequireManualRetry() async throws {
        makeSession()
        let invalid = try await acceptedStart()
        await invalid.value
        XCTAssertEqual(session.error?.phoneText, "Enter a valid ws:// or wss:// URL.")
        XCTAssertEqual(transport.connects, 0)
        XCTAssertEqual(speech.starts, 0)

        session.serverURL = "ws://localhost:8080/conversation"
        transport.connectError = TestError.failed
        let failed = try await acceptedStart()
        await failed.value
        XCTAssertEqual(session.error?.phoneText, "Could not connect to the server.")
        XCTAssertEqual(session.state, .disconnected)
        XCTAssertEqual(transport.connects, 1)
        XCTAssertEqual(speech.starts, 0)

        transport.connectError = nil
        speech.startError = SpeechCaptureError.microphoneDenied
        let denied = try await acceptedStart()
        await denied.value
        XCTAssertEqual(session.error?.phoneText, SpeechCaptureError.microphoneDenied.message)
        XCTAssertEqual(session.state, .ready)
        XCTAssertFalse(session.isConversationActive)
        XCTAssertEqual(speech.starts, 1)

        speech.startError = nil
        let retry = try await acceptedStart()
        await retry.value
        XCTAssertEqual(transport.connects, 2)
        XCTAssertEqual(speech.starts, 2)
        XCTAssertNil(session.error?.phoneText)
    }

    func testDisconnectInvalidatesHandshakeBeforeReplacementConnect() async throws {
        makeSession()
        session.serverURL = "ws://localhost:8080/conversation"
        transport.holdConnect = true
        let held = expectation(description: "Start handshake held")
        transport.onConnectHeld = { held.fulfill() }
        let start = try await acceptedStart()
        await fulfillment(of: [held], timeout: 2)
        session.disconnect() // The Disconnect button and background teardown both use this.
        transport.holdConnect = false
        await connect()
        transport.pendingConnect?.resume()
        transport.pendingConnect = nil
        await start.value
        XCTAssertEqual(session.state, .ready)
        XCTAssertEqual(transport.connects, 2)
        XCTAssertEqual(speech.starts, 0)
        XCTAssertNil(session.error?.phoneText)
    }

    func testHandshakeCompletingWhileInactiveCannotStartUntilSceneIsActive() async throws {
        makeSession()
        session.serverURL = "ws://localhost:8080/conversation"
        transport.holdConnect = true
        let transportHeld = expectation(description: "Start handshake held")
        transport.onConnectHeld = { transportHeld.fulfill() }
        let scene = AsyncTestGate()
        let sceneHeld = expectation(description: "Wait for active scene after handshake")
        scene.onWait = { sceneHeld.fulfill() }
        var active = true
        let start = try await acceptedStart { isCurrent in
            if !active { try? await scene.wait(after: 0, named: "scene activation") }
            return active && isCurrent()
        }
        await fulfillment(of: [transportHeld], timeout: 2)
        active = false
        transport.pendingConnect?.resume()
        transport.pendingConnect = nil
        await fulfillment(of: [sceneHeld], timeout: 2)
        XCTAssertEqual(session.state, .ready)
        XCTAssertEqual(speech.starts, 0)
        // Backgrounding invalidates the pending Start even if the phone immediately returns.
        session.disconnect()
        active = true
        scene.signal()
        await start.value
        XCTAssertEqual(session.state, .disconnected)
        XCTAssertEqual(speech.starts, 0)
        XCTAssertNil(session.error?.phoneText)
    }

    func testColdHandoffWaitsForActivationAndIsConsumedOnce() async throws {
        makeSession()
        session.serverURL = "ws://localhost:8080/conversation"
        let scene = AsyncTestGate()
        let held = expectation(description: "Shortcut waiting for active scene")
        scene.onWait = { held.fulfill() }
        let handoff = Task { @MainActor in
            await self.session.requestConversationStart { isCurrent in
                (try? await scene.wait(after: 0, named: "scene activation")) != nil && isCurrent()
            }
        }
        await fulfillment(of: [held], timeout: 2)
        XCTAssertEqual(transport.connects, 0)
        XCTAssertEqual(speech.starts, 0)
        guard case .alreadyInProgress = await requestStart() else { return XCTFail("A second handoff was accepted") }
        scene.signal()
        guard case .accepted(let start) = await handoff.value else { return XCTFail("Active scene did not accept Start") }
        await start.value
        XCTAssertEqual(speech.starts, 1)
        session.endConversation()
        scene.signal()
        XCTAssertEqual(transport.connects, 1)
        XCTAssertEqual(speech.starts, 1)
        XCTAssertEqual(session.state, .ready)
    }

    func testBackgroundBeforeColdHandoffActivationDoesNotReplayOnOrdinaryLaunch() async throws {
        makeSession()
        session.serverURL = "ws://localhost:8080/conversation"
        let scene = AsyncTestGate()
        let held = expectation(description: "Cold handoff waiting for activation")
        scene.onWait = { held.fulfill() }
        let handoff = Task { @MainActor in
            await self.session.requestConversationStart { _ in
                // Simulate the app becoming active on a later, ordinary launch.
                (try? await scene.wait(after: 0, named: "scene activation")) != nil
            }
        }
        await fulfillment(of: [held], timeout: 2)
        session.disconnect() // App-level background notification.
        scene.signal()
        guard case .unavailable = await handoff.value else { return XCTFail("An interrupted Start was replayed") }
        XCTAssertEqual(session.state, .disconnected)
        XCTAssertEqual(transport.connects, 0)
        XCTAssertEqual(speech.starts, 0)
        XCTAssertNil(session.error?.phoneText)
    }

    func testUnavailableOrCancelledHandoffDoesNotReplayOnLaterActivation() async throws {
        makeSession()
        session.serverURL = "ws://localhost:8080/conversation"
        guard case .unavailable = await session.requestConversationStart(whenActive: { _ in false }) else {
            return XCTFail("Unavailable scene accepted Start")
        }
        let scene = AsyncTestGate()
        let held = expectation(description: "Shortcut waiting before cancellation")
        scene.onWait = { held.fulfill() }
        let handoff = Task { @MainActor in
            await self.session.requestConversationStart { _ in
                try? await scene.wait(after: 0, named: "scene activation")
                return true // Even a racing success must not outlive the cancelled invocation.
            }
        }
        await fulfillment(of: [held], timeout: 2)
        handoff.cancel()
        scene.signal()
        guard case .unavailable = await handoff.value else { return XCTFail("Cancelled handoff accepted Start") }
        XCTAssertEqual(transport.connects, 0)
        await connect()
        XCTAssertEqual(speech.starts, 0)
        let explicitRetry = try await acceptedStart()
        await explicitRetry.value
        XCTAssertEqual(speech.starts, 1)
    }

    private func requestStart() async -> SessionController.StartRequest {
        await session.requestConversationStart { $0() }
    }

    private func acceptedStart(
        whenActive: @escaping @MainActor (@MainActor () -> Bool) async -> Bool = { $0() }
    ) async throws -> Task<Void, Never> {
        guard case .accepted(let attempt) = await session.requestConversationStart(whenActive: whenActive) else {
            throw AsyncTestGate.Failure(description: "Expected Start to be accepted")
        }
        return attempt
    }

    // MARK: Hands-free conversation

    func testStartConversationListensAndSilenceTimerOnlyRunsAfterSpeech() async {
        makeSession()
        await connect()
        await session.startConversation()
        XCTAssertTrue(session.isConversationActive)
        XCTAssertEqual(session.state, .recording)
        XCTAssertEqual(session.statusText, "Listening")
        XCTAssertEqual(timer.seconds, 300)
        // No speech yet: no silence countdown, so nothing can submit.
        XCTAssertNil(silence.action)
        speech.onSpeech?()
        XCTAssertEqual(silence.seconds, 4.0)
        XCTAssertNotNil(silence.action)
        session.disconnect()
    }

    func testVoiceActivityAfterSpeechRestartsCountdownWithoutTranscriptChange() async {
        makeSession()
        await connect()
        await session.startConversation()
        speech.onSpeech?()
        XCTAssertEqual(silence.schedules, 1)
        speech.onVoiceActivity?()
        XCTAssertEqual(silence.schedules, 2)
        XCTAssertEqual(silence.seconds, SessionController.silenceSeconds)
        XCTAssertNotNil(silence.action)
        session.disconnect()
    }

    func testVoiceActivityBeforeSpeechSchedulesNoCountdown() async {
        makeSession()
        await connect()
        await session.startConversation()
        speech.onVoiceActivity?()
        XCTAssertEqual(silence.schedules, 0)
        XCTAssertNil(silence.action)
        session.disconnect()
    }

    func testVoiceActivityDuringReplyDoesNotInterrupt() async throws {
        makeSession()
        await connect()
        await session.startConversation()
        try await startReply()
        player.onStarted?()
        try await waitUntil("overlap capture") { self.speech.starts == 2 }
        let stops = player.stops
        speech.onVoiceActivity?()
        XCTAssertEqual(session.state, .playing)
        XCTAssertEqual(player.stops, stops)
        XCTAssertEqual(silence.schedules, 0)
    }

    func testVoiceActivityRestartsOnlyWithinWindowOfLastTranscriptChange() async {
        makeSession()
        await connect()
        speech.text = "secret words"
        await session.startConversation()
        XCTAssertEqual(SessionController.voiceActivityWindowSeconds, 10)
        speech.onSpeech?()
        clock = clock.addingTimeInterval(9.9)
        speech.onVoiceActivity?()
        XCTAssertEqual(silence.schedules, 2)
        clock = clock.addingTimeInterval(0.1)
        speech.onVoiceActivity?()
        XCTAssertEqual(silence.schedules, 2, "10 s past the last word no longer restarts")
        clock = clock.addingTimeInterval(5)
        speech.onVoiceActivity?()
        XCTAssertEqual(silence.schedules, 2)
        XCTAssertNotNil(silence.action, "The last countdown is still pending and submits")
        let sent = expectation(description: "Silence sends a frame")
        transport.onSend = { sent.fulfill() }
        silence.fire()
        await fulfillment(of: [sent], timeout: 2)
        let submitted = notices.filter { $0.hasPrefix("Capture submitted") }
        XCTAssertEqual(submitted, ["Capture submitted: silence, 12 UTF-8 bytes, 1 voice-activity restarts"])
        session.disconnect()
    }

    func testSilenceSubmitLogsOneContentFreeNotice() async {
        makeSession()
        await connect()
        speech.text = "secret words"
        await session.startConversation()
        speech.onSpeech?()
        let sent = expectation(description: "Silence sends a frame")
        transport.onSend = { sent.fulfill() }
        silence.fire()
        await fulfillment(of: [sent], timeout: 2)
        let submitted = notices.filter { $0.hasPrefix("Capture submitted") }
        XCTAssertEqual(submitted, ["Capture submitted: silence, 12 UTF-8 bytes, 0 voice-activity restarts"])
        XCTAssertTrue((notices + logs).allSatisfy { !$0.contains("secret") })
        session.disconnect()
    }

    func testCaptureLimitSubmitLogsContentFreeNotice() async {
        makeSession()
        await connect()
        speech.text = "secret words"
        await session.startConversation()
        let sent = expectation(description: "Capture limit sends a frame")
        transport.onSend = { sent.fulfill() }
        timer.fire()
        await fulfillment(of: [sent], timeout: 2)
        let submitted = notices.filter { $0.hasPrefix("Capture submitted") }
        XCTAssertEqual(submitted, ["Capture submitted: capture limit, 12 UTF-8 bytes, 0 voice-activity restarts"])
        XCTAssertTrue((notices + logs).allSatisfy { !$0.contains("secret") })
        session.disconnect()
    }

    func testSilenceAfterSpeechSubmitsOnceAndRestartsOnMoreSpeech() async {
        makeSession()
        await connect()
        await session.startConversation()
        speech.onSpeech?()
        let first = silence.action
        speech.onSpeech?()
        XCTAssertEqual(silence.schedules, 2, "Each transcript change restarts the countdown")
        _ = first
        let sent = expectation(description: "Silence sends a frame")
        transport.onSend = { sent.fulfill() }
        silence.fire()
        await fulfillment(of: [sent], timeout: 2)
        XCTAssertEqual(transport.sent.count, 1)
        XCTAssertEqual(session.state, .waiting)
        XCTAssertEqual(session.statusText, "Waiting for reply")
        XCTAssertNil(timer.action, "Capture limit is cancelled after submission")
        XCTAssertNil(silence.action)
        XCTAssertEqual(speech.finishes, 1)
    }

    func testSpeechCallbackAfterSubmissionDoesNotRestartSilenceTimer() async {
        makeSession()
        await connect()
        await session.startConversation()
        speech.onSpeech?()
        let late = speech.onSpeech
        await session.submitCapture()
        XCTAssertEqual(session.state, .waiting)
        late?()
        XCTAssertNil(silence.action)
    }

    func testStaleSilenceTimerCannotSubmitNewCapture() async {
        makeSession()
        await connect()
        await session.startConversation()
        speech.onSpeech?()
        let oldSilence = silence.action
        session.disconnect()
        await connect()
        await session.startConversation()
        oldSilence?()
        await Task.yield()
        await Task.yield()
        XCTAssertEqual(session.state, .recording)
        XCTAssertTrue(transport.sent.isEmpty)
        session.disconnect()
    }

    func testCaptureLimitWithoutSpeechKeepsListeningInActiveConversation() async throws {
        makeSession()
        await connect()
        speech.text = "  "
        await session.startConversation()
        XCTAssertEqual(speech.starts, 1)
        timer.fire()
        try await speech.events.wait(until: { self.speech.starts >= 2 }, named: "listening restarted after empty capture")
        XCTAssertEqual(session.state, .recording)
        XCTAssertTrue(session.isConversationActive)
        XCTAssertTrue(transport.sent.isEmpty)
        session.disconnect()
    }

    func testFinalizationFailureEndsConversationWithVisibleError() async {
        makeSession()
        await connect()
        await session.startConversation()
        speech.finishError = SpeechCaptureError.noFinalResult
        speech.onSpeech?()
        await session.submitCapture()
        XCTAssertEqual(session.state, .ready)
        XCTAssertFalse(session.isConversationActive)
        XCTAssertEqual(session.error?.phoneText, SpeechCaptureError.noFinalResult.message)
        XCTAssertTrue(transport.sent.isEmpty)
        XCTAssertNil(silence.action)
        XCTAssertEqual(speech.starts, 1, "A failing recognizer must not retry in a loop")
    }

    func testStartupErrorsAreVisibleAndEndConversation() async {
        makeSession()
        await connect()
        for error in [SpeechCaptureError.microphoneDenied, .unsupportedLocale, .modelPreparationFailed] {
            speech.startError = error
            await session.startConversation()
            XCTAssertEqual(session.state, .ready)
            XCTAssertFalse(session.isConversationActive)
            XCTAssertFalse(session.isPreparing)
            XCTAssertEqual(session.error?.phoneText, error.message)
        }
        // A new attempt clears the old error.
        speech.startError = nil
        await session.startConversation()
        XCTAssertNil(session.error?.phoneText)
        session.disconnect()
    }

    func testPreparationIsVisibleWhileModelIsPrepared() async throws {
        makeSession()
        await connect()
        speech.holdStart = true
        let starting = AsyncTestGate.Operation { await self.session.startConversation() }
        defer { starting.cancel() }
        try await speech.events.wait(until: { self.speech.pendingStart != nil }, named: "model preparation callback held")
        XCTAssertEqual(session.statusText, "Preparing speech recognition")
        XCTAssertTrue(session.isPreparing)
        speech.pendingStart?.resume()
        speech.pendingStart = nil
        try await starting.join(named: "model preparation returned")
        XCTAssertFalse(session.isPreparing)
        XCTAssertEqual(session.statusText, "Listening")
        session.disconnect()
    }

    func testStartConversationRequiresReadyAndIsNotReentrant() async {
        makeSession()
        await session.startConversation()
        XCTAssertEqual(speech.starts, 0)
        XCTAssertFalse(session.isConversationActive)
        await connect()
        await session.startConversation()
        await session.startConversation()
        XCTAssertEqual(speech.starts, 1)
        session.disconnect()
    }

    func testEndConversationWhileListeningCancelsCaptureAndKeepsConnection() async {
        makeSession()
        await connect()
        await session.startConversation()
        speech.onSpeech?()
        session.endConversation()
        XCTAssertFalse(session.isConversationActive)
        XCTAssertEqual(session.state, .ready)
        XCTAssertEqual(speech.cancels, 1)
        XCTAssertNil(timer.action)
        XCTAssertNil(silence.action)
        XCTAssertEqual(transport.disconnects, 0)
        await session.submitCapture()
        XCTAssertTrue(transport.sent.isEmpty)
        // A fresh conversation can start on the same connection.
        await session.startConversation()
        XCTAssertEqual(session.state, .recording)
        session.disconnect()
    }

    func testEndConversationDuringPreparationIgnoresLateStart() async throws {
        makeSession()
        await connect()
        speech.holdStart = true
        let starting = AsyncTestGate.Operation { await self.session.startConversation() }
        defer { starting.cancel() }
        try await speech.events.wait(until: { self.speech.pendingStart != nil }, named: "preparation callback held before End")
        session.endConversation()
        XCTAssertEqual(session.state, .ready)
        XCTAssertFalse(session.isPreparing)
        speech.pendingStart?.resume()
        speech.pendingStart = nil
        try await starting.join(named: "preparation returned after End")
        XCTAssertEqual(session.state, .ready)
        XCTAssertNil(timer.action)
        session.disconnect()
    }

    func testEndConversationDuringFinalizationDoesNotSendLateTranscript() async throws {
        makeSession()
        await connect()
        await session.startConversation()
        speech.holdFinish = true
        let submitting = AsyncTestGate.Operation { await self.session.submitCapture() }
        defer { submitting.cancel() }
        try await speech.events.wait(until: { self.speech.pendingFinish != nil }, named: "finalization callback held before End")
        XCTAssertEqual(session.statusText, "Finishing speech recognition")
        session.endConversation()
        speech.pendingFinish?.resume(returning: "discard me")
        speech.pendingFinish = nil
        try await submitting.join(named: "finalization returned after End")
        XCTAssertEqual(session.state, .ready)
        XCTAssertTrue(transport.sent.isEmpty)
        XCTAssertEqual(speech.starts, 1)
        session.disconnect()
    }

    func testEndConversationIsNoOpWhenInactive() async {
        makeSession()
        await connect()
        session.endConversation()
        XCTAssertEqual(speech.cancels, 0)
        XCTAssertEqual(session.state, .ready)
    }

    func testDisconnectEndsConversation() async {
        makeSession()
        await connect()
        await session.startConversation()
        session.disconnect()
        XCTAssertFalse(session.isConversationActive)
        XCTAssertFalse(session.isPreparing)
        XCTAssertNil(silence.action)
    }

    // MARK: Call

    private static let callRefused = "iOS did not start the call. End any other call and try again."

    func testStartRequestsExactlyOneCallBeforeCapture() async throws {
        makeSession()
        await connect()
        var speechStartsAtCall: Int?
        call.onStart = { speechStartsAtCall = self.speech.starts }
        call.holdStart = true
        let starting = AsyncTestGate.Operation { await self.session.startConversation() }
        defer { starting.cancel() }
        try await call.events.wait(until: { self.call.pendingStart != nil }, named: "call start held")
        XCTAssertEqual(speechStartsAtCall, 0)
        XCTAssertEqual(speech.starts, 0)
        XCTAssertFalse(session.isConversationActive)
        XCTAssertTrue(session.isCallActive)
        await session.startConversation()
        guard case .alreadyInProgress = await requestStart() else {
            return XCTFail("A second Start was accepted while the call was starting")
        }
        XCTAssertEqual(call.starts.count, 1)
        call.pendingStart?.resume()
        call.pendingStart = nil
        try await starting.join(named: "call started")
        XCTAssertTrue(session.isConversationActive)
        XCTAssertEqual(session.state, .recording)
        XCTAssertEqual(speech.starts, 1)
        XCTAssertEqual(call.starts.count, 1)
        XCTAssertTrue(call.ends.isEmpty)
    }

    func testPlayerOpensOncePerCallAndClosesWhenItEnds() async {
        makeSession()
        await connect()
        await session.startConversation()
        XCTAssertEqual(player.opens, 1)
        XCTAssertEqual(player.closes, 0)
        session.endConversation()
        session.endConversation()
        XCTAssertEqual(player.closes, 1)
        await connect()
        await session.startConversation()
        XCTAssertEqual(player.opens, 2)
        call.onEnded?(call.id(1), false)
        XCTAssertEqual(player.closes, 2)
    }

    func testRepliesDoNotReopenThePlayerAndRouteChangeKeepsTheCall() async throws {
        makeSession()
        await connect()
        await session.startConversation()
        try await startReply()
        player.onStarted?()
        player.routeChange()
        try await waitUntil("listening") { self.session.state == .recording }
        XCTAssertEqual(player.opens, 1)
        XCTAssertEqual(player.closes, 0)
        XCTAssertTrue(session.isConversationActive)
    }

    func testPlayerOpenFailureEndsTheCallAsFailed() async {
        makeSession()
        await connect()
        player.failOpen = true
        await session.startConversation()
        XCTAssertFalse(session.isConversationActive)
        XCTAssertEqual(call.ends, [FakeCall.End(id: call.id(0), failed: true)])
        XCTAssertEqual(player.closes, 1)
    }

    func testExplicitStartRequestsOneCall() async throws {
        makeSession()
        session.serverURL = "ws://localhost:8080/conversation"
        let start = try await acceptedStart()
        await start.value
        XCTAssertEqual(call.starts.count, 1)
        XCTAssertEqual(speech.starts, 1)
        XCTAssertEqual(session.state, .recording)
    }

    func testRefusedOrTimedOutCallLeavesConversationInactiveAndConnectionAsItWas() async throws {
        makeSession()
        await connect()
        call.startError = TestError.failed
        await session.startConversation()
        XCTAssertFalse(session.isConversationActive)
        XCTAssertFalse(session.isCallActive)
        XCTAssertEqual(session.state, .ready)
        XCTAssertEqual(speech.starts, 0)
        XCTAssertEqual(session.error?.phoneText, Self.callRefused)
        XCTAssertEqual(transport.disconnects, 0)
        XCTAssertTrue(call.ends.isEmpty)

        // The system does not finish starting the call within its limit.
        call.startError = nil
        call.holdStart = true
        let starting = AsyncTestGate.Operation { await self.session.startConversation() }
        defer { starting.cancel() }
        try await call.events.wait(until: { self.call.pendingStart != nil }, named: "call start held")
        call.pendingStart?.resume(throwing: TestError.failed)
        call.pendingStart = nil
        try await starting.join(named: "timed-out call returned")
        XCTAssertFalse(session.isConversationActive)
        XCTAssertEqual(session.state, .ready)
        XCTAssertEqual(speech.starts, 0)
        XCTAssertEqual(session.error?.phoneText, Self.callRefused)
        XCTAssertEqual(transport.disconnects, 0)

        // Start from Disconnected keeps the connection it opened.
        session.disconnect()
        call.holdStart = false
        call.startError = TestError.failed
        let start = try await acceptedStart()
        await start.value
        XCTAssertEqual(session.state, .ready)
        XCTAssertFalse(session.isConversationActive)
        XCTAssertEqual(speech.starts, 0)
        XCTAssertEqual(session.error?.phoneText, Self.callRefused)

        call.startError = nil
        await session.startConversation()
        XCTAssertEqual(session.state, .recording)
        XCTAssertNil(session.error?.phoneText)
    }

    func testCallThatDidNotStartLogsOnlyErrorDomainAndCode() async {
        makeSession()
        await connect()
        call.startError = NSError(domain: "com.apple.CallKit.error.requesttransaction", code: 1,
                                  userInfo: [NSLocalizedDescriptionKey: "not for the log"])
        await session.startConversation()
        XCTAssertEqual(logs.last, "Call did not start: com.apple.CallKit.error.requesttransaction code 1")
        XCTAssertEqual(session.error?.phoneText, Self.callRefused)
    }

    func testCallEndedEndsConversationInReadyRecordingAndWaiting() async {
        // Recording: the connection stays open.
        makeSession()
        await connect()
        await session.startConversation()
        call.endFromSystem()
        XCTAssertFalse(session.isConversationActive)
        XCTAssertFalse(session.isCallActive)
        XCTAssertEqual(session.state, .ready)
        XCTAssertEqual(speech.cancels, 1)
        XCTAssertNil(timer.action)
        XCTAssertEqual(transport.disconnects, 0)
        XCTAssertTrue(call.ends.isEmpty, "iOS already ended the call")

        // Ready within a conversation (muted).
        await session.startConversation()
        call.setMuted(true)
        XCTAssertEqual(session.state, .ready)
        XCTAssertTrue(session.isConversationActive)
        call.endFromSystem()
        XCTAssertFalse(session.isConversationActive)
        XCTAssertFalse(session.isMuted)
        XCTAssertEqual(session.statusText, "Connected")
        XCTAssertEqual(transport.disconnects, 0)

        // Waiting: the reply is still arriving, so the connection closes.
        await session.startConversation()
        await session.submitCapture()
        XCTAssertEqual(session.state, .waiting)
        call.endFromSystem()
        XCTAssertFalse(session.isConversationActive)
        XCTAssertEqual(session.state, .disconnected)
        XCTAssertTrue(call.ends.isEmpty)
    }

    func testCallEndedInBackgroundDisconnects() async {
        makeSession()
        await connect()
        await session.startConversation()
        call.endFromSystem(inBackground: true)
        XCTAssertFalse(session.isConversationActive)
        XCTAssertEqual(session.state, .disconnected)
        XCTAssertEqual(transport.disconnects, 1)
        XCTAssertNil(session.error?.phoneText)
        XCTAssertTrue(call.ends.isEmpty)
    }

    func testEndConversationAndDisconnectEndCallNormallyOnce() async {
        makeSession()
        await connect()
        await session.startConversation()
        session.endConversation()
        session.endConversation()
        session.disconnect()
        XCTAssertEqual(call.ends, [FakeCall.End(id: call.id(0), failed: false)])
        XCTAssertFalse(session.isCallActive)

        await connect()
        await session.startConversation()
        session.disconnect()
        session.disconnect()
        XCTAssertEqual(call.ends.last, FakeCall.End(id: call.id(1), failed: false))
        XCTAssertEqual(call.ends.count, 2)
        // The provider's own end callback for that call is stale.
        call.onEnded?(call.id(1), false)
        XCTAssertEqual(call.ends.count, 2)
    }

    func testFailuresEndCallAsFailedOnce() async {
        let failures: [(String, @MainActor (SessionControllerTests) async -> Void)] = [
            ("recognition failure", { $0.speech.onFailure?() }),
            ("finalization failure", { test in
                test.speech.finishError = SpeechCaptureError.noFinalResult
                await test.session.submitCapture()
            }),
        ]
        for (name, fail) in failures {
            makeSession()
            await connect()
            await session.startConversation()
            await fail(self)
            XCTAssertFalse(session.isConversationActive, name)
            XCTAssertFalse(session.isCallActive, name)
            XCTAssertEqual(call.ends, [FakeCall.End(id: call.id(0), failed: true)], name)
            session.endConversation()
            session.disconnect()
            XCTAssertEqual(call.ends.count, 1, name)
        }

        makeSession()
        await connect()
        speech.startError = SpeechCaptureError.microphoneDenied
        await session.startConversation()
        XCTAssertEqual(call.ends, [FakeCall.End(id: call.id(0), failed: true)])
    }

    func testMuteWhileListeningCancelsCaptureAndSendsNothing() async throws {
        makeSession()
        await connect()
        await session.startConversation()
        speech.onSpeech?()
        let oldSilence = silence.action
        call.setMuted(true)
        XCTAssertTrue(session.isMuted)
        XCTAssertTrue(session.isConversationActive)
        XCTAssertEqual(session.state, .ready)
        XCTAssertEqual(session.statusText, "Muted")
        XCTAssertEqual(speech.cancels, 1)
        XCTAssertNil(timer.action)
        XCTAssertNil(silence.action)
        XCTAssertNil(session.error?.phoneText)
        oldSilence?()
        await Task.yield()
        await Task.yield()
        await session.submitCapture()
        XCTAssertTrue(transport.sent.isEmpty)
        XCTAssertEqual(transport.disconnects, 0)
        XCTAssertTrue(call.ends.isEmpty)

        call.setMuted(false)
        try await speech.events.wait(until: { self.speech.starts >= 2 }, named: "listening resumed after unmute")
        XCTAssertFalse(session.isMuted)
        XCTAssertEqual(session.state, .recording)
        XCTAssertEqual(session.statusText, "Listening")
        XCTAssertTrue(transport.sent.isEmpty)
    }

    func testMuteWhileCallStartsKeepsMicrophoneClosed() async {
        makeSession()
        await connect()
        call.onStart = { [unowned self] in self.call.setMuted(true) }
        await session.startConversation()
        XCTAssertTrue(session.isConversationActive)
        XCTAssertTrue(session.isMuted)
        XCTAssertEqual(session.state, .ready)
        XCTAssertEqual(speech.starts, 0)
    }

    func testMuteWhilePreparingDiscardsLateStart() async throws {
        makeSession()
        await connect()
        speech.holdStart = true
        let starting = AsyncTestGate.Operation { await self.session.startConversation() }
        defer { starting.cancel() }
        try await speech.events.wait(until: { self.speech.pendingStart != nil }, named: "preparation held before Mute")
        call.setMuted(true)
        XCTAssertEqual(session.state, .ready)
        XCTAssertFalse(session.isPreparing)
        speech.pendingStart?.resume()
        speech.pendingStart = nil
        try await starting.join(named: "preparation returned after Mute")
        XCTAssertEqual(session.state, .ready)
        XCTAssertTrue(session.isConversationActive)
        XCTAssertNil(timer.action)
        XCTAssertEqual(session.statusText, "Muted")
    }

    func testMuteWhileFinalizingDoesNotSendLateTranscript() async throws {
        makeSession()
        await connect()
        await session.startConversation()
        speech.holdFinish = true
        let submitting = AsyncTestGate.Operation { await self.session.submitCapture() }
        defer { submitting.cancel() }
        try await speech.events.wait(until: { self.speech.pendingFinish != nil }, named: "finalization held before Mute")
        call.setMuted(true)
        speech.pendingFinish?.resume(returning: "discard me")
        speech.pendingFinish = nil
        try await submitting.join(named: "finalization returned after Mute")
        XCTAssertEqual(session.state, .ready)
        XCTAssertTrue(session.isConversationActive)
        XCTAssertTrue(transport.sent.isEmpty)
        XCTAssertEqual(speech.starts, 1)
    }

    func testMuteWhileWaitingKeepsTurn() async {
        makeSession()
        await connect()
        await session.startConversation()
        await session.submitCapture()
        call.setMuted(true)
        XCTAssertTrue(session.isMuted)
        XCTAssertEqual(session.state, .waiting)
        XCTAssertTrue(session.isConversationActive)
        XCTAssertEqual(transport.sent.count, 1)
        XCTAssertEqual(transport.disconnects, 0)
    }

    // MARK: Overlap capture during replies (#114)

    private func waitUntil(_ named: String, _ condition: @escaping () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTFail("Timed out: \(named)")
    }

    /// Submits a turn and plays the reply's first audio chunk, optionally with agent.done.
    private func startReply(done: Bool = false) async throws {
        await session.submitCapture()
        transport.frames = [
            .string(#"{"type":"agent.sentence","index":0,"text":"hi"}"#),
            .string(#"{"type":"agent.audio","sequence":0,"sentence":0,"data":"AAA="}"#),
        ]
        if done { transport.frames.append(.string(#"{"type":"agent.done","sentences":1,"chunks":1}"#)) }
        try await waitUntil("player begun") { self.player.onStarted != nil }
    }

    func testOverlapCaptureStartsWhenPlayerStartsNotWhileWaiting() async throws {
        makeSession()
        await connect()
        await session.startConversation()
        try await startReply()
        XCTAssertEqual(session.state, .waiting)
        XCTAssertEqual(speech.starts, 1)
        player.onStarted?()
        XCTAssertEqual(session.state, .playing)
        try await waitUntil("overlap capture") { self.speech.starts == 2 }
        XCTAssertEqual(session.state, .playing)
    }

    func testOverlapCaptureDoesNotStartWhileMuted() async throws {
        makeSession()
        await connect()
        await session.startConversation()
        try await startReply()
        call.setMuted(true)
        player.onStarted?()
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(session.state, .playing)
        XCTAssertEqual(speech.starts, 1)
    }

    /// Plays the first chunk, waits for the overlap capture, then speaks over the reply.
    private func bargeIn(done: Bool = false) async throws {
        try await startReply(done: done)
        player.onStarted?()
        try await waitUntil("overlap capture") { self.speech.starts == 2 }
        speech.onSpeech?()
    }

    private func pushReplyFrames(audio: Int = 0, done: Bool = false) {
        for i in 0..<audio {
            transport.frames.append(.string(#"{"type":"agent.audio","sequence":\#(i + 1),"sentence":0,"data":"AAA="}"#))
        }
        if done { transport.frames.append(.string(#"{"type":"agent.done","sentences":1,"chunks":\#(audio + 1)}"#)) }
    }

    func testSpeechDuringReplyStopsPlayerAndStartsListening() async throws {
        makeSession()
        await connect()
        await session.startConversation()
        try await startReply()
        player.onStarted?()
        try await waitUntil("overlap capture") { self.speech.starts == 2 }
        let stops = player.stops
        let silences = silence.schedules
        let limits = timer.schedules
        speech.onSpeech?()
        XCTAssertEqual(player.stops, stops + 1)
        XCTAssertEqual(session.state, .recording)
        XCTAssertEqual(session.statusText, "Listening")
        XCTAssertEqual(silence.schedules, silences + 1)
        XCTAssertEqual(timer.schedules, limits + 1)
        XCTAssertEqual(timer.seconds, SessionController.captureLimitSeconds)
        XCTAssertEqual(transport.sent.count, 1)
        XCTAssertNil(session.error?.phoneText)
        XCTAssertTrue(logs.isEmpty)
    }

    func testInterruptedReplyDropsAudioAndDoneClearsIt() async throws {
        makeSession()
        await connect()
        await session.startConversation()
        try await bargeIn()
        let stops = player.stops
        pushReplyFrames(audio: 2, done: true)
        try await waitUntil("done clears reply") { self.player.stops > stops }
        XCTAssertEqual(player.enqueues, 1, "Only the chunk played before barge-in")
        XCTAssertEqual(player.begins, 1)
        XCTAssertEqual(sentSummary(transport.sent), ["user.text", "user.heard 0"])
        XCTAssertEqual(session.state, .recording)
        XCTAssertNil(session.error?.phoneText)
        XCTAssertEqual(transport.disconnects, 0)
    }

    func testInterruptedReplyStillValidatesFrames() async throws {
        makeSession()
        await connect()
        await session.startConversation()
        try await bargeIn()
        transport.frames.append(.string(#"{"type":"agent.audio","sequence":5,"sentence":0,"data":"AAA="}"#))
        try await waitUntil("invalid frame disconnects") { self.session.state == .disconnected }
        XCTAssertNotNil(session.error?.phoneText)
    }

    // MARK: Listening tones (#138)

    func testSilenceSubmitPlaysSubmittedToneOnce() async {
        makeSession()
        await connect()
        speech.text = "hello"
        await session.startConversation()
        speech.onSpeech?()
        let sent = expectation(description: "sent")
        transport.onSend = { sent.fulfill() }
        silence.fire()
        await fulfillment(of: [sent], timeout: 2)
        XCTAssertEqual(tones.plays, [.submitted])
        session.disconnect()
    }

    func testCaptureLimitSubmitPlaysSubmittedToneOnce() async {
        makeSession()
        await connect()
        speech.text = "hello"
        await session.startConversation()
        let sent = expectation(description: "sent")
        transport.onSend = { sent.fulfill() }
        timer.fire()
        await fulfillment(of: [sent], timeout: 2)
        XCTAssertEqual(tones.plays, [.submitted])
        session.disconnect()
    }

    func testSubmitHeldBehindInterruptedReplyPlaysSubmittedToneWhenHeldNotWhenSent() async throws {
        makeSession()
        await connect()
        await session.startConversation()
        speech.text = "next question"
        try await bargeIn()
        XCTAssertEqual(tones.plays, [.submitted, .bargeIn], "first turn's tone, then one barge-in tone")
        await session.submitCapture()
        XCTAssertEqual(tones.plays, [.submitted, .bargeIn, .submitted])
        pushReplyFrames(audio: 1, done: true)
        try await waitUntil("held text sent") { self.transport.sent.count == 3 }
        XCTAssertEqual(sentSummary(transport.sent), ["user.text", "user.heard 0", "user.text"])
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(tones.plays, [.submitted, .bargeIn, .submitted])
    }

    func testBargeInPlaysBargeInToneOnceAndNoSubmittedTone() async throws {
        makeSession()
        await connect()
        await session.startConversation()
        try await bargeIn()
        speech.onSpeech?()
        XCTAssertEqual(tones.plays, [.submitted, .bargeIn], "first turn's tone, then one barge-in tone")
    }

    func testEmptyTranscriptPlaysNoTone() async throws {
        makeSession()
        await connect()
        speech.text = "  "
        await session.startConversation()
        await session.submitCapture()
        XCTAssertTrue(tones.plays.isEmpty)
        session.disconnect()
    }

    func testOverLongTranscriptPlaysNoTone() async throws {
        makeSession()
        await connect()
        speech.text = String(repeating: "a", count: 16385)
        await session.startConversation()
        await session.submitCapture()
        XCTAssertNotNil(session.error)
        XCTAssertTrue(tones.plays.isEmpty)
        session.disconnect()
    }

    func testCaptureFailurePlaysNoTone() async {
        makeSession()
        await connect()
        await session.startConversation()
        speech.finishError = SpeechCaptureError.noFinalResult
        await session.submitCapture()
        XCTAssertTrue(tones.plays.isEmpty)
    }

    func testMuteDuringUtterancePlaysNoTone() async throws {
        makeSession()
        await connect()
        await session.startConversation()
        speech.holdFinish = true
        let submitting = AsyncTestGate.Operation { await self.session.submitCapture() }
        defer { submitting.cancel() }
        try await speech.events.wait(until: { self.speech.pendingFinish != nil }, named: "finalization held")
        call.setMuted(true)
        speech.pendingFinish?.resume(returning: "discard me")
        speech.pendingFinish = nil
        try await submitting.join(named: "finalization returned")
        XCTAssertTrue(tones.plays.isEmpty)
    }

    func testReplyEndedByRouteChangePlaysNoTone() async throws {
        makeSession()
        await connect()
        await session.startConversation()
        try await startReply()
        player.onStarted?()
        try await waitUntil("overlap capture") { self.speech.starts == 2 }
        player.routeChange()
        try await waitUntil("listening") { self.session.state == .recording }
        XCTAssertEqual(tones.plays, [.submitted], "Only the first turn's tone")
    }

    func testStartingCapturePlaysNoTone() async {
        makeSession()
        await connect()
        await session.startConversation()
        XCTAssertEqual(session.state, .recording)
        XCTAssertTrue(tones.plays.isEmpty)
        session.disconnect()
    }

    func testReplyThatPlaysToTheEndPlaysNoTone() async throws {
        makeSession()
        await connect()
        player.holdEnd = true
        await session.startConversation()
        try await startReply(done: true)
        player.onStarted?()
        try await waitUntil("end stream pending") { self.player.pendingEnd != nil }
        player.drain()
        try await waitUntil("next turn") { self.session.state == .recording }
        XCTAssertEqual(tones.plays, [.submitted], "Only the first turn's tone")
    }

    func testTranscriptBeforeDoneIsHeldAndSentOnceWhenDoneArrives() async throws {
        makeSession()
        await connect()
        await session.startConversation()
        speech.text = "next question"
        try await bargeIn()
        await session.submitCapture()
        XCTAssertEqual(session.state, .waiting)
        try await waitUntil("heard sent") { self.transport.sent.count == 2 }
        XCTAssertEqual(sentSummary(transport.sent), ["user.text", "user.heard 0"], "Reported at barge-in, before agent.done")
        pushReplyFrames(audio: 1, done: true)
        try await waitUntil("held text sent") { self.transport.sent.count == 3 }
        let frame = try XCTUnwrap(transport.sent.last)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(frame.utf8)) as? [String: String])
        XCTAssertEqual(json, ["type": "user.text", "text": "next question"])
        XCTAssertEqual(session.state, .waiting)
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(sentSummary(transport.sent), ["user.text", "user.heard 0", "user.text"])
        XCTAssertEqual(transport.disconnects, 0)
    }

    func testTranscriptAfterDoneIsSentAtOnce() async throws {
        makeSession()
        await connect()
        await session.startConversation()
        speech.text = "next question"
        try await bargeIn()
        pushReplyFrames(audio: 1, done: true)
        try await waitUntil("frames consumed") { self.transport.frames.isEmpty }
        for _ in 0..<20 { await Task.yield() }
        await session.submitCapture()
        XCTAssertEqual(sentSummary(transport.sent), ["user.text", "user.heard 0", "user.text"])
        XCTAssertEqual(session.state, .waiting)
    }

    func testBargeInAfterReplyFullyArrivedSendsAtOnce() async throws {
        makeSession()
        await connect()
        player.holdEnd = true
        await session.startConversation()
        try await startReply(done: true)
        player.onStarted?()
        try await waitUntil("overlap capture") { self.speech.starts == 2 }
        try await waitUntil("end stream pending") { self.player.pendingEnd != nil }
        speech.onSpeech?()
        XCTAssertEqual(session.state, .recording)
        await session.submitCapture()
        XCTAssertEqual(sentSummary(transport.sent), ["user.text", "user.heard 0", "user.text"])
        XCTAssertEqual(session.state, .waiting)
    }

    func testEmptyTranscriptAfterBargeInSendsNothingAndKeepsListening() async throws {
        makeSession()
        await connect()
        await session.startConversation()
        try await bargeIn()
        speech.text = "  "
        await session.submitCapture()
        XCTAssertEqual(transport.sent.count, 1)
        XCTAssertEqual(session.state, .recording)
        XCTAssertEqual(speech.starts, 3)
    }

    func testDrainWithoutBargeInTurnsOverlapCaptureIntoNextTurn() async throws {
        makeSession()
        await connect()
        player.holdEnd = true
        await session.startConversation()
        try await startReply(done: true)
        player.onStarted?()
        try await waitUntil("overlap capture") { self.speech.starts == 2 }
        try await waitUntil("end stream pending") { self.player.pendingEnd != nil }
        let cancels = speech.cancels
        let limits = timer.schedules
        player.drain()
        try await waitUntil("next turn") { self.session.state == .recording }
        XCTAssertEqual(speech.starts, 2, "No restart")
        XCTAssertEqual(speech.cancels, cancels)
        XCTAssertEqual(timer.schedules, limits + 1)
        XCTAssertEqual(session.statusText, "Listening")
        // The handed-over capture reacts to speech like any turn.
        let silences = silence.schedules
        speech.onSpeech?()
        XCTAssertEqual(silence.schedules, silences + 1)
        await session.submitCapture()
        XCTAssertEqual(sentSummary(transport.sent), ["user.text", "user.heard 1", "user.text"])
    }

    // MARK: Heard report (#162)

    /// A reply with one chunk per sentence. Sequence numbers run across the sentences.
    private func replyFrames(_ sentences: Range<Int>, done: Bool = false) -> [URLSessionWebSocketTask.Message] {
        var frames: [URLSessionWebSocketTask.Message] = []
        for i in sentences {
            frames.append(.string(#"{"type":"agent.sentence","index":\#(i),"text":"Sentence \#(i)."}"#))
            frames.append(.string(#"{"type":"agent.audio","sequence":\#(i),"sentence":\#(i),"data":"AAA="}"#))
        }
        if done { frames.append(.string(#"{"type":"agent.done","sentences":\#(sentences.upperBound),"chunks":\#(sentences.upperBound)}"#)) }
        return frames
    }

    func testFullyPlayedReplyReportsEverySentenceOnceBeforeTheNextText() async throws {
        makeSession()
        await connect()
        player.holdEnd = true
        await session.startConversation()
        await session.submitCapture()
        transport.frames = replyFrames(0..<4, done: true)
        try await waitUntil("end stream pending") { self.player.pendingEnd != nil }
        XCTAssertEqual(player.sentences, [0, 1, 2, 3])
        XCTAssertEqual(transport.sent.count, 1, "Nothing is reported while the reply plays")
        player.drain()
        try await waitUntil("next turn") { self.session.state == .recording }
        await session.submitCapture()
        XCTAssertEqual(sentSummary(transport.sent), ["user.text", "user.heard 4", "user.text"])
        XCTAssertEqual(transport.sent[1], #"{"type":"user.heard","sentences":4}"#)
    }

    func testBargeInAfterTwoOfFourReportsTwoAndCancelledSendsTheHeldText() async throws {
        makeSession()
        await connect()
        await session.startConversation()
        speech.text = "next question"
        await session.submitCapture()
        transport.frames = replyFrames(0..<2)
        try await waitUntil("two sentences queued") { self.player.enqueues == 2 }
        player.onStarted?()
        try await waitUntil("overlap capture") { self.speech.starts == 2 }
        player.sentencesStarted = 2
        speech.onSpeech?()
        await session.submitCapture()
        XCTAssertEqual(session.state, .waiting)
        try await waitUntil("heard sent") { self.transport.sent.count == 2 }
        XCTAssertEqual(sentSummary(transport.sent), ["user.text", "user.heard 2"])
        // Frames already on their way are validated and dropped, then the server cancels.
        transport.frames = replyFrames(2..<3) + [.string(#"{"type":"agent.cancelled"}"#)]
        try await waitUntil("held text sent") { self.transport.sent.count == 3 }
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(transport.sent[2].utf8)) as? [String: String])
        XCTAssertEqual(json, ["type": "user.text", "text": "next question"])
        XCTAssertEqual(player.enqueues, 2)
        XCTAssertEqual(session.state, .waiting)
        XCTAssertEqual(transport.disconnects, 0)
        XCTAssertNil(session.error)
    }

    func testRouteChangeBeforePlaybackStartedReportsZero() async throws {
        makeSession()
        await connect()
        await session.startConversation()
        try await startReply()
        XCTAssertEqual(session.state, .waiting)
        player.routeChange()
        try await waitUntil("heard sent") { self.transport.sent.count == 2 }
        XCTAssertEqual(sentSummary(transport.sent), ["user.text", "user.heard 0"])
        XCTAssertEqual(transport.disconnects, 0)
    }

    // MARK: Agent status lines (CVS-151)

    private func status(_ text: String) -> URLSessionWebSocketTask.Message {
        .string(#"{"type":"agent.status","text":"\#(text)"}"#)
    }

    /// Submits a turn and delivers `frames` while it waits for the reply.
    private func waitWithFrames(_ frames: [URLSessionWebSocketTask.Message]) async throws {
        makeSession()
        await connect()
        await session.startConversation()
        await session.submitCapture()
        XCTAssertEqual(session.state, .waiting)
        transport.frames = frames
        try await waitUntil("frames read") { self.transport.frames.isEmpty }
        await settle()
    }

    func testStatusWhileWaitingIsSpokenOnceWithListening() async throws {
        try await waitWithFrames([status("Reading the file")])
        XCTAssertEqual(speaker.texts, ["Reading the file"])
        try await waitUntil("status capture") { self.speech.starts == 2 }
        let cancels = speech.cancels
        speaker.finishSpeaking()
        await settle()
        XCTAssertEqual(speaker.texts, ["Reading the file"])
        XCTAssertEqual(speech.cancels, cancels + 1, "Listening for the status stops with it")
        XCTAssertEqual(session.state, .waiting)
        XCTAssertEqual(sentSummary(transport.sent), ["user.text"])
        XCTAssertTrue(speaker.phrases.isEmpty)
    }

    func testNewerStatusReplacesAnUnspokenOne() async throws {
        try await waitWithFrames([status("One"), status("Two"), status("Three")])
        XCTAssertEqual(speaker.texts, ["One"])
        speaker.finishSpeaking()
        XCTAssertEqual(speaker.texts, ["One", "Three"])
        speaker.finishSpeaking()
        await settle()
        XCTAssertEqual(speaker.texts, ["One", "Three"])
    }

    func testNoStatusIsSpokenWhileMutedAndMutingStopsOne() async throws {
        try await waitWithFrames([status("One"), status("Two")])
        call.setMuted(true)
        XCTAssertEqual(speaker.stops, 1)
        speaker.finishSpeaking()
        transport.frames = [status("Three")]
        try await waitUntil("frame read") { self.transport.frames.isEmpty }
        await settle()
        XCTAssertEqual(speaker.texts, ["One"], "Nothing is spoken while muted, and the pending status is dropped")
        XCTAssertEqual(session.state, .waiting)
    }

    func testNoStatusIsSpokenAfterReplyAudioStarts() async throws {
        try await waitWithFrames([status("One"), status("Two")])
        transport.frames = [
            .string(#"{"type":"agent.sentence","index":0,"text":"hi"}"#),
            .string(#"{"type":"agent.audio","sequence":0,"sentence":0,"data":"AAA="}"#),
            status("Three"),
        ]
        try await waitUntil("frames read") { self.transport.frames.isEmpty }
        await settle()
        XCTAssertEqual(speaker.stops, 1, "The first audio chunk stops the status")
        speaker.finishSpeaking()
        XCTAssertEqual(speaker.texts, ["One"])
        XCTAssertNotNil(player.onStarted)
    }

    func testSpeakingOverAStatusInterruptsTheTurn() async throws {
        try await waitWithFrames([status("Running tests")])
        try await waitUntil("status capture") { self.speech.starts == 2 }
        speech.text = "never mind"
        speech.onSpeech?()
        XCTAssertEqual(session.state, .recording)
        XCTAssertEqual(speaker.stops, 1)
        XCTAssertEqual(tones.plays, [.submitted, .bargeIn])
        try await waitUntil("heard sent") { self.transport.sent.count == 2 }
        XCTAssertEqual(transport.sent[1], #"{"type":"user.heard","sentences":0}"#)
        await session.submitCapture()
        XCTAssertEqual(session.state, .waiting, "Held until the server cancels the reply")
        transport.frames = [status("Late"), .string(#"{"type":"agent.cancelled"}"#)]
        try await waitUntil("held text sent") { self.transport.sent.count == 3 }
        XCTAssertEqual(sentSummary(transport.sent), ["user.text", "user.heard 0", "user.text"])
        XCTAssertEqual(speaker.texts, ["Running tests"])
        XCTAssertEqual(transport.disconnects, 0)
    }

    func testReplyWithoutStatusesSpeaksNothing() async throws {
        makeSession()
        await connect()
        await session.startConversation()
        try await startReply()
        XCTAssertEqual(speech.starts, 1, "No listening while waiting without a status")
        pushReplyFrames(done: true)
        player.onStarted?()
        try await waitUntil("next turn") { self.session.state == .recording }
        XCTAssertEqual(sentSummary(transport.sent), ["user.text", "user.heard 1"])
        XCTAssertTrue(speaker.texts.isEmpty)
        XCTAssertEqual(speaker.stops, 0)
    }

    func testMidReplyFailureReportsWhatWasHeardThenEndsWithoutReconnecting() async throws {
        makeSession()
        await startActive()
        let id = call.id(0)
        try await startReply()
        player.onStarted?()
        player.sentencesStarted = 1
        // The server closes as soon as it has the report.
        transport.onSend = { [weak self] in
            guard let self, self.transport.sent.last?.contains("user.heard") == true else { return }
            XCTAssertEqual(self.transport.disconnects, 0, "Reported before the connection is closed")
            self.transport.onDisconnect?(.closeCode(1011))
        }
        transport.frames = Array(replyFrames(1..<2)) + [.string(#"{"type":"agent.failed"}"#)]
        try await waitUntil("reply cut short") { self.session.error == .replyCutShort }
        await settle()
        XCTAssertEqual(sentSummary(transport.sent), ["user.text", "user.heard 1"])
        XCTAssertEqual(speaker.phrases, [.replyCutShort])
        XCTAssertEqual(session.state, .disconnected)
        XCTAssertNil(retry.action)
        XCTAssertTrue(call.reconnecting.isEmpty)
        speaker.finishSpeaking()
        XCTAssertEqual(call.ends, [.init(id: id, failed: true)])
    }

    func testFailureAfterABargeInReportSendsNoSecondReportAndDropsTheHeldText() async throws {
        makeSession()
        await startActive()
        try await bargeIn()
        await session.submitCapture()
        XCTAssertEqual(session.state, .waiting)
        try await waitUntil("heard sent") { self.transport.sent.count == 2 }
        transport.frames.append(.string(#"{"type":"agent.failed"}"#))
        try await waitUntil("reply cut short") { self.session.error == .replyCutShort }
        await settle()
        XCTAssertEqual(sentSummary(transport.sent), ["user.text", "user.heard 0"])
        XCTAssertEqual(session.state, .disconnected)
        XCTAssertFalse(session.isConversationActive)
        XCTAssertEqual(speaker.phrases, [.replyCutShort])
    }

    func testCancelledWithoutAReportIsAProtocolError() async throws {
        makeSession()
        await startActive()
        try await startReply()
        transport.frames.append(.string(#"{"type":"agent.cancelled"}"#))
        try await waitUntil("disconnected") { self.session.state == .disconnected }
        XCTAssertEqual(session.error, .receiveFailed)
        XCTAssertEqual(sentSummary(transport.sent), ["user.text"])
    }

    func testEndConversationAfterDoneReportsWhatPlayedOnce() async throws {
        makeSession()
        await connect()
        player.holdEnd = true
        await session.startConversation()
        try await startReply(done: true)
        player.onStarted?()
        try await waitUntil("end stream pending") { self.player.pendingEnd != nil }
        player.sentencesStarted = 1
        session.endConversation()
        session.endConversation()
        await settle()
        XCTAssertEqual(sentSummary(transport.sent), ["user.text", "user.heard 1"])
        XCTAssertEqual(session.state, .ready)
        XCTAssertEqual(transport.disconnects, 0)
    }

    func testDroppedConnectionSendsNoReport() async throws {
        makeSession()
        await startActive()
        try await startReply()
        player.onStarted?()
        player.sentencesStarted = 1
        await dropConnection()
        XCTAssertEqual(session.state, .reconnecting)
        await fireRetry()
        XCTAssertEqual(session.state, .recording)
        XCTAssertEqual(sentSummary(transport.sent), ["user.text"])
    }

    func testEndBeforeDoneAndPlaybackFailureSendNoReport() async throws {
        for failPlayback in [false, true] {
            makeSession()
            await startActive()
            player.failBegin = failPlayback
            await session.submitCapture()
            transport.frames = replyFrames(0..<1)
            try await waitUntil("player begun") { self.player.begins == 1 }
            if !failPlayback { session.endConversation() }
            try await waitUntil("disconnected") { self.session.state == .disconnected }
            await settle()
            XCTAssertEqual(sentSummary(transport.sent), ["user.text"])
        }
    }

    // MARK: Audio route change (#133)

    func testRouteChangeMidReplyDropsTheRestAndListensAgain() async throws {
        makeSession()
        await connect()
        await session.startConversation()
        try await startReply()
        player.onStarted?()
        try await waitUntil("overlap capture") { self.speech.starts == 2 }
        let stops = player.stops
        let limits = timer.schedules
        player.routeChange()
        try await waitUntil("listening") { self.session.state == .recording }
        XCTAssertEqual(player.stops, stops + 1)
        XCTAssertEqual(speech.starts, 2, "The overlap capture becomes the turn")
        XCTAssertEqual(timer.schedules, limits + 1)
        XCTAssertNil(session.error)
        XCTAssertTrue(speaker.phrases.isEmpty)
        XCTAssertEqual(transport.disconnects, 0)
        // Frames still arriving are validated and dropped, never played.
        let enqueues = player.enqueues
        pushReplyFrames(audio: 2, done: true)
        try await waitUntil("frames consumed") { self.transport.frames.isEmpty }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(player.enqueues, enqueues)
        XCTAssertEqual(transport.disconnects, 0)
        XCTAssertTrue(session.isConversationActive)
        speech.text = "next"
        await session.submitCapture()
        XCTAssertEqual(sentSummary(transport.sent), ["user.text", "user.heard 0", "user.text"])
    }

    func testRouteChangeWhileDrainingAfterDoneListensAgain() async throws {
        makeSession()
        await connect()
        player.holdEnd = true
        await session.startConversation()
        try await startReply(done: true)
        player.onStarted?()
        try await waitUntil("overlap capture") { self.speech.starts == 2 }
        try await waitUntil("end stream pending") { self.player.pendingEnd != nil }
        player.routeChange()
        try await waitUntil("listening") { self.session.state == .recording }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(session.state, .recording)
        XCTAssertNil(session.error)
        XCTAssertEqual(transport.disconnects, 0)
        XCTAssertEqual(speech.starts, 2)
        speech.text = "next"
        await session.submitCapture()
        XCTAssertEqual(sentSummary(transport.sent), ["user.text", "user.heard 0", "user.text"])
    }

    func testRouteChangeWhileMutedStaysMutedAndDoesNotListen() async throws {
        makeSession()
        await connect()
        await session.startConversation()
        try await startReply()
        player.onStarted?()
        try await waitUntil("overlap capture") { self.speech.starts == 2 }
        call.setMuted(true)
        let starts = speech.starts
        player.routeChange()
        try await waitUntil("ready") { self.session.state == .ready }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(session.state, .ready)
        XCTAssertTrue(session.isMuted)
        XCTAssertEqual(speech.starts, starts)
        XCTAssertNil(session.error)
        XCTAssertEqual(transport.disconnects, 0)
        pushReplyFrames(audio: 1, done: true)
        try await waitUntil("frames consumed") { self.transport.frames.isEmpty }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(session.state, .ready)
        XCTAssertEqual(speech.starts, starts)
    }

    func testFailingRestartAfterRouteChangeEndsTheCall() async throws {
        makeSession()
        await connect()
        await session.startConversation()
        try await startReply()
        player.onStarted?()
        try await waitUntil("overlap capture") { self.speech.starts == 2 }
        player.routeChange()
        try await waitUntil("listening") { self.session.state == .recording }
        pushReplyFrames(audio: 0, done: true)
        try await waitUntil("frames consumed") { self.transport.frames.isEmpty }
        for _ in 0..<20 { await Task.yield() }
        // The next reply starts a fresh engine, which fails.
        player.failBegin = true
        speech.text = "next"
        await session.submitCapture()
        transport.frames = [
            .string(#"{"type":"agent.sentence","index":0,"text":"hi"}"#),
            .string(#"{"type":"agent.audio","sequence":0,"sentence":0,"data":"AAA="}"#),
        ]
        try await waitUntil("playback failed") { self.session.error == .playbackFailed }
        XCTAssertEqual(session.state, .disconnected)
        XCTAssertFalse(session.isConversationActive)
    }

    func testMuteCancelsOverlapCapture() async throws {
        makeSession()
        await connect()
        await session.startConversation()
        try await startReply()
        player.onStarted?()
        try await waitUntil("overlap capture") { self.speech.starts == 2 }
        let cancels = speech.cancels
        call.setMuted(true)
        XCTAssertEqual(speech.cancels, cancels + 1)
        XCTAssertEqual(session.state, .playing)
        XCTAssertTrue(session.isMuted)
        // The cancelled capture can't interrupt.
        let stops = player.stops
        speech.onSpeech?()
        XCTAssertEqual(session.state, .playing)
        XCTAssertEqual(player.stops, stops)
    }

    func testUnmuteDuringPlayingStartsOverlapCapture() async throws {
        makeSession()
        await connect()
        await session.startConversation()
        try await startReply()
        call.setMuted(true)
        player.onStarted?()
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(speech.starts, 1)
        call.setMuted(false)
        try await waitUntil("overlap capture") { self.speech.starts == 2 }
        XCTAssertEqual(session.state, .playing)
        speech.onSpeech?()
        XCTAssertEqual(session.state, .recording)
    }

    func testMuteWhileHoldingTextDiscardsItWhileReplyKeepsDraining() async throws {
        makeSession()
        await connect()
        await session.startConversation()
        try await bargeIn()
        await session.submitCapture()
        XCTAssertEqual(session.state, .waiting)
        call.setMuted(true)
        XCTAssertEqual(session.state, .ready)
        pushReplyFrames(audio: 1, done: true)
        try await waitUntil("frames consumed") { self.transport.frames.isEmpty }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(sentSummary(transport.sent), ["user.text", "user.heard 0"], "The held text was discarded")
        XCTAssertNil(session.error?.phoneText)
        XCTAssertEqual(transport.disconnects, 0)
        XCTAssertEqual(session.state, .ready)
    }

    func testEndConversationDuringBargeInBeforeDoneDisconnects() async throws {
        makeSession()
        await connect()
        await session.startConversation()
        try await bargeIn()
        session.endConversation()
        XCTAssertEqual(session.state, .disconnected)
        XCTAssertEqual(transport.disconnects, 1)
    }

    func testEndConversationDuringBargeInAfterDoneKeepsReady() async throws {
        makeSession()
        await connect()
        await session.startConversation()
        try await bargeIn()
        pushReplyFrames(audio: 1, done: true)
        try await waitUntil("frames consumed") { self.transport.frames.isEmpty }
        for _ in 0..<20 { await Task.yield() }
        session.endConversation()
        XCTAssertEqual(session.state, .ready)
        XCTAssertEqual(transport.disconnects, 0)
    }

    func testCaptureFailureDuringReplyBeforeDoneDisconnects() async throws {
        makeSession()
        await connect()
        await session.startConversation()
        try await startReply()
        player.onStarted?()
        try await waitUntil("overlap capture") { self.speech.starts == 2 }
        speech.onFailure?()
        XCTAssertEqual(session.state, .disconnected)
        XCTAssertEqual(transport.disconnects, 1)
        XCTAssertNotNil(session.error?.phoneText)
    }

    func testCaptureFailureAfterBargeInBeforeDoneDisconnects() async throws {
        makeSession()
        await connect()
        await session.startConversation()
        try await bargeIn()
        speech.onFailure?()
        XCTAssertEqual(session.state, .disconnected)
        XCTAssertEqual(transport.disconnects, 1)
    }

    func testStaleCallCallbacksAreIgnored() async throws {
        makeSession()
        await connect()
        await session.startConversation()
        let oldID = call.id(0)
        session.endConversation()

        // A late callback while the next call is still starting.
        call.holdStart = true
        let starting = AsyncTestGate.Operation { await self.session.startConversation() }
        defer { starting.cancel() }
        try await call.events.wait(until: { self.call.pendingStart != nil }, named: "second call start held")
        call.onEnded?(oldID, false)
        XCTAssertTrue(session.isCallActive)
        call.pendingStart?.resume()
        call.pendingStart = nil
        try await starting.join(named: "second call started")
        XCTAssertEqual(session.state, .recording)

        call.onMuteChanged?(oldID, true)
        call.onEnded?(oldID, true)
        call.onMuteChanged?(UUID(), true)
        call.onEnded?(UUID(), false)
        XCTAssertFalse(session.isMuted)
        XCTAssertTrue(session.isConversationActive)
        XCTAssertEqual(session.state, .recording)
        XCTAssertEqual(transport.disconnects, 0)

        call.setMuted(true)
        XCTAssertTrue(session.isMuted)
        call.endFromSystem()
        XCTAssertFalse(session.isConversationActive)
        XCTAssertEqual(call.ends, [FakeCall.End(id: oldID, failed: false)])
    }

    func testConversationStartedAtLifecycle() async {
        makeSession()
        await connect()
        XCTAssertNil(session.conversationStartedAt)
        let before = Date()
        await session.startConversation()
        XCTAssertTrue(session.isConversationActive)
        XCTAssertNotNil(session.conversationStartedAt)
        XCTAssertGreaterThanOrEqual(session.conversationStartedAt!, before)
        session.endConversation()
        XCTAssertNil(session.conversationStartedAt)
    }

    func testConversationStartedAtClearsWhenCallEnds() async {
        makeSession()
        await connect()
        await session.startConversation()
        XCTAssertNotNil(session.conversationStartedAt)
        call.endFromSystem()
        XCTAssertNil(session.conversationStartedAt)
    }

    func testConversationStartedAtClearsOnCaptureFailure() async {
        makeSession()
        await connect()
        speech.startError = TestError.failed
        await session.startConversation()
        XCTAssertFalse(session.isConversationActive)
        XCTAssertNil(session.conversationStartedAt)
    }

    func testConversationStartedAtClearsOnDisconnect() async {
        makeSession()
        await connect()
        await session.startConversation()
        XCTAssertNotNil(session.conversationStartedAt)
        session.disconnect()
        XCTAssertNil(session.conversationStartedAt)
    }

    func testHasServerAddress() {
        makeSession()
        session.serverURL = SessionController.exampleURL
        XCTAssertFalse(session.hasServerAddress)
        session.serverURL = ""
        XCTAssertFalse(session.hasServerAddress)
        session.serverURL = "  \n "
        XCTAssertFalse(session.hasServerAddress)
        session.serverURL = "ws://100.64.0.12:8080/conversation"
        XCTAssertTrue(session.hasServerAddress)
    }

    func testServerDisplayName() {
        makeSession()
        session.serverURL = "ws://100.64.0.12:8080/conversation"
        XCTAssertEqual(session.serverDisplayName, "100.64.0.12:8080")
        session.serverURL = "wss://example.com/conversation"
        XCTAssertEqual(session.serverDisplayName, "example.com")
        session.serverURL = "http://example.com:80/x"
        XCTAssertNil(session.serverDisplayName)
        session.serverURL = "not a url"
        XCTAssertNil(session.serverDisplayName)
        session.serverURL = SessionController.exampleURL
        XCTAssertNil(session.serverDisplayName)
        session.serverURL = ""
        XCTAssertNil(session.serverDisplayName)
    }
}

private enum TestError: Error { case failed }

/// Each sent frame as its type, plus the count for `user.heard` (such as "user.heard 2").
func sentSummary(_ sent: [String]) -> [String] {
    sent.map { text in
        let json = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
        let type = json["type"] as? String ?? "?"
        guard let sentences = json["sentences"] as? Int else { return type }
        return "\(type) \(sentences)"
    }
}

/// Shared with other test files that need a call for Start.
@MainActor
final class FakeCall: ConversationCall {
    struct End: Equatable {
        let id: UUID
        let failed: Bool
    }
    let events = AsyncTestGate()
    var onEnded: ((UUID, Bool) -> Void)?
    var onMuteChanged: ((UUID, Bool) -> Void)?
    private(set) var starts: [UUID] = []
    private(set) var ends: [End] = []
    var startError: Error?
    var holdStart = false
    var onStart: (() -> Void)?
    var pendingStart: CheckedContinuation<Void, Error>?
    func start(id: UUID) async throws {
        starts.append(id)
        onStart?()
        if let startError { throw startError }
        if holdStart {
            try await withCheckedThrowingContinuation {
                pendingStart = $0
                events.signal()
            }
        }
    }
    func end(id: UUID, failed: Bool) { ends.append(End(id: id, failed: failed)) }
    struct Reconnecting: Equatable {
        let id: UUID
        let value: Bool
    }
    private(set) var reconnecting: [Reconnecting] = []
    func setReconnecting(id: UUID, _ reconnecting: Bool) {
        self.reconnecting.append(Reconnecting(id: id, value: reconnecting))
    }
    /// The id of the nth call started, or a fresh id (that matches nothing) if there was none.
    func id(_ index: Int) -> UUID { index < starts.count ? starts[index] : UUID() }
    /// iOS ends the latest call (for example from the Phone UI or another call).
    func endFromSystem(inBackground: Bool = false) {
        guard let id = starts.last else { return }
        onEnded?(id, inBackground)
    }
    func setMuted(_ muted: Bool) {
        guard let id = starts.last else { return }
        onMuteChanged?(id, muted)
    }
}

@MainActor
final class FakeTransport: ConversationTransport {
    var onDisconnect: ((DisconnectReason) -> Void)?
    var connects = 0
    var disconnects = 0
    var url: URL?
    var sent: [String] = []
    var onSend: (() -> Void)?
    var connectError: Error?
    var sendError: Error?
    var holdConnect = false
    var failNextConnects = 0
    var receiveError: Error?
    var onConnectHeld: (() -> Void)?
    var pendingConnect: CheckedContinuation<Void, Never>?
    func connect(to url: URL) async throws {
        connects += 1
        self.url = url
        if let connectError { throw connectError }
        if failNextConnects > 0 {
            failNextConnects -= 1
            throw TestError.failed
        }
        if holdConnect {
            guard !Task.isCancelled else { throw CancellationError() }
            await withCheckedContinuation {
                pendingConnect = $0
                onConnectHeld?()
            }
        }
    }
    var frames: [URLSessionWebSocketTask.Message] = []
    func receive() async throws -> URLSessionWebSocketTask.Message {
        while true {
            if let receiveError { self.receiveError = nil; throw receiveError }
            if !frames.isEmpty { return frames.removeFirst() }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }
    /// `news.ready` frames, kept out of `sent`.
    var readies = 0
    func send(text: String) async throws {
        if text == #"{"type":"news.ready"}"# { readies += 1; return }
        if let sendError { throw sendError }
        sent.append(text)
        onSend?()
    }
    func disconnect() { disconnects += 1 }
}

@MainActor
final class FakeSpeech: SpeechCapture {
    let events = AsyncTestGate()
    var starts = 0
    var cancels = 0
    var text = "hello"
    var startError: Error?
    var finishError: Error?
    var onFailure: (() -> Void)?
    var holdStart = false
    var holdFinish = false
    var pendingStart: CheckedContinuation<Void, Never>?
    var pendingFinish: CheckedContinuation<String, Never>?
    var onSpeech: (() -> Void)?
    var onVoiceActivity: (() -> Void)?
    func start(onSpeech: @escaping () -> Void, onVoiceActivity: @escaping () -> Void, onFailure: @escaping () -> Void) async throws {
        starts += 1
        self.onSpeech = onSpeech
        self.onVoiceActivity = onVoiceActivity
        self.onFailure = onFailure
        if let startError { throw startError }
        guard !Task.isCancelled else { throw CancellationError() }
        if holdStart {
            await withCheckedContinuation {
                pendingStart = $0
                events.signal()
            }
        }
        events.signal()
    }
    var finishes = 0
    func finish() async throws -> String {
        finishes += 1
        if let finishError { throw finishError }
        guard !Task.isCancelled else { throw CancellationError() }
        if holdFinish {
            return await withCheckedContinuation {
                pendingFinish = $0
                events.signal()
            }
        }
        return text
    }
    func cancel() { cancels += 1 }
}

@MainActor
final class FakeTimer: CaptureTimer {
    var seconds: TimeInterval?
    var schedules = 0
    var action: (() -> Void)?
    func schedule(after seconds: TimeInterval, action: @escaping () -> Void) {
        schedules += 1
        self.seconds = seconds
        self.action = action
    }
    func cancel() { action = nil }
    func fire() {
        let callback = action
        action = nil
        callback?()
    }
}

@MainActor
final class FakePlayer: ConversationPlayer {
    var opens = 0
    var closes = 0
    var failOpen = false
    func open() throws {
        opens += 1
        if failOpen { throw ResponseError.invalid }
    }
    func close() { closes += 1 }
    var stops = 0
    var begins = 0
    var enqueues = 0
    var onStarted: (() -> Void)?
    var onRouteChange: (() -> Void)?
    var holdEnd = false
    var failBegin = false
    var pendingEnd: CheckedContinuation<Void, Error>?
    private var routeStopped = false
    /// Like PCMPlayer: settles a pending drain with CancellationError, then calls back.
    func routeChange() {
        routeStopped = true
        pendingEnd?.resume(throwing: CancellationError())
        pendingEnd = nil
        onRouteChange?()
    }
    func beginStream(onStarted: @escaping () -> Void, onFailure: @escaping () -> Void,
                     onRouteChange: @escaping () -> Void) throws {
        begins += 1
        if failBegin { throw ResponseError.invalid }
        routeStopped = false
        self.onStarted = onStarted
        self.onRouteChange = onRouteChange
    }
    var sentencesStarted = 0
    /// The sentence index of each chunk enqueued.
    var sentences: [Int] = []
    func enqueue(pcm: Data, sentence: Int) throws {
        if routeStopped { throw CancellationError() }
        enqueues += 1
        sentences.append(sentence)
    }
    func endStream() async throws {
        if routeStopped { throw CancellationError() }
        guard holdEnd else { return }
        try await withCheckedThrowingContinuation { pendingEnd = $0 }
    }
    func drain() {
        pendingEnd?.resume()
        pendingEnd = nil
    }
    func stop() {
        stops += 1
        pendingEnd?.resume(throwing: CancellationError())
        pendingEnd = nil
    }
}

/// Records the listening tones the controller plays.
@MainActor
final class FakeTones: TonePlayer {
    private(set) var plays: [ListeningTone] = []
    private(set) var stops = 0
    func play(_ tone: ListeningTone) { plays.append(tone) }
    func stopTones() { stops += 1 }
}

/// Records phrases and holds their completions until the test finishes them.
@MainActor
final class FakeSpeaker: PhraseSpeaker {
    private(set) var phrases: [FixedPhrase] = []
    private(set) var texts: [String] = []
    private(set) var headlines: [String] = []
    private(set) var stops = 0
    var onStop: (() -> Void)?
    private var completions: [@MainActor () -> Void] = []
    func speak(text: String, completion: @escaping @MainActor () -> Void) {
        texts.append(text)
        completions.append(completion)
    }
    func speak(_ phrase: FixedPhrase, completion: @escaping @MainActor () -> Void) {
        phrases.append(phrase)
        completions.append(completion)
    }
    func speak(headline: String, completion: @escaping @MainActor () -> Void) {
        headlines.append(headline)
        completions.append(completion)
    }
    /// The count of each grouped "N things finished" phrase.
    private(set) var groups: [Int] = []
    func speak(finished count: Int, completion: @escaping @MainActor () -> Void) {
        groups.append(count)
        completions.append(completion)
    }
    func stop() {
        stops += 1
        completions = []
        onStop?()
    }
    /// The phrase finished playing.
    func finishSpeaking() {
        let pending = completions
        completions = []
        for completion in pending { completion() }
    }
}

// MARK: Reconnecting

extension SessionControllerTests {
    private func settle() async { for _ in 0..<40 { await Task.yield() } }

    private func startActive() async {
        await connect()
        await session.startConversation()
        XCTAssertEqual(session.state, .recording)
    }

    private func dropConnection() async {
        transport.onDisconnect?(.closeCode(1006))
        await settle()
    }

    private func fireRetry() async {
        retry.fire()
        await settle()
    }

    func testReconnectingStatusAndConstants() async {
        makeSession()
        XCTAssertEqual(SessionController.reconnectWindowSeconds, 60)
        XCTAssertEqual(SessionController.reconnectDelays, [1, 2, 4, 8])
        XCTAssertEqual(SessionController.connectionLostPhraseLimitSeconds, 5)
        await startActive()
        await dropConnection()
        XCTAssertEqual(session.statusText, "Reconnecting")
        call.setMuted(true)
        XCTAssertEqual(session.statusText, "Reconnecting")
    }

    func testTransportDisconnectEntersReconnecting() async {
        makeSession()
        await startActive()
        let id = call.id(0)
        let stops = player.stops
        let cancels = speech.cancels
        await dropConnection()
        XCTAssertEqual(session.state, .reconnecting)
        XCTAssertTrue(session.isConversationActive)
        XCTAssertNil(session.error)
        XCTAssertTrue(call.ends.isEmpty)
        XCTAssertEqual(call.reconnecting, [.init(id: id, value: true)])
        XCTAssertEqual(speaker.phrases, [.reconnecting])
        XCTAssertGreaterThan(player.stops, stops)
        XCTAssertGreaterThan(speech.cancels, cancels)
        XCTAssertTrue(transport.sent.isEmpty)
        XCTAssertEqual(window.seconds, 60)
        XCTAssertEqual(retry.seconds, 1)
        XCTAssertEqual(transport.disconnects, 1)
    }

    func testReceiveTransportErrorEntersReconnecting() async throws {
        makeSession()
        await startActive()
        transport.receiveError = URLError(.networkConnectionLost)
        try await waitUntil("reconnecting") { self.session.state == .reconnecting }
        XCTAssertNil(session.error)
        XCTAssertTrue(session.isConversationActive)
        XCTAssertEqual(call.reconnecting.map(\.value), [true])
        XCTAssertEqual(speaker.phrases, [.reconnecting])
    }

    func testSendFailureEntersReconnecting() async {
        makeSession()
        await startActive()
        transport.sendError = URLError(.networkConnectionLost)
        await session.submitCapture()
        XCTAssertEqual(session.state, .reconnecting)
        XCTAssertNil(session.error)
        XCTAssertTrue(session.isConversationActive)
        XCTAssertTrue(call.ends.isEmpty)
        XCTAssertEqual(call.reconnecting.map(\.value), [true])
        XCTAssertEqual(speaker.phrases, [.reconnecting])
    }

    func testResponseErrorStillFailsTheConversation() async throws {
        makeSession()
        await startActive()
        transport.frames = [.string(#"{"type":"agent.done","sentences":1,"chunks":1}"#)]
        try await waitUntil("disconnected") { self.session.state == .disconnected }
        XCTAssertEqual(session.error, .receiveFailed)
        XCTAssertFalse(session.isConversationActive)
        XCTAssertEqual(call.ends.map(\.failed), [true])
        XCTAssertTrue(call.reconnecting.isEmpty)
        XCTAssertTrue(speaker.phrases.isEmpty)
    }

    func testDropWithoutConversationBehavesAsBefore() async {
        makeSession()
        await connect()
        await dropConnection()
        XCTAssertEqual(session.state, .disconnected)
        XCTAssertEqual(session.error, .connectionLost)
        XCTAssertTrue(call.reconnecting.isEmpty)
        XCTAssertTrue(speaker.phrases.isEmpty)
        XCTAssertNil(retry.action)
    }

    func testRetryDelaysAreOneTwoFourThenEight() async {
        makeSession()
        await startActive()
        await dropConnection()
        transport.failNextConnects = 100
        var delays = [retry.seconds]
        for _ in 0..<5 {
            await fireRetry()
            delays.append(retry.seconds)
        }
        XCTAssertEqual(delays, [1, 2, 4, 8, 8, 8])
        XCTAssertEqual(transport.connects, 6)
        XCTAssertEqual(transport.url?.absoluteString, session.serverURL + "?phone=" + session.phoneIdentifier)
        XCTAssertEqual(session.state, .reconnecting)
    }

    func testNextAttemptIsOnlyScheduledAfterThePreviousFailed() async {
        makeSession()
        await startActive()
        await dropConnection()
        transport.holdConnect = true
        let schedules = retry.schedules
        await fireRetry()
        XCTAssertEqual(transport.connects, 2)
        XCTAssertEqual(retry.schedules, schedules)
        transport.holdConnect = false
        transport.pendingConnect?.resume()
        transport.pendingConnect = nil
        await settle()
        XCTAssertEqual(session.state, .recording)
    }

    func testSuccessfulAttemptResumesListening() async throws {
        makeSession()
        await startActive()
        let id = call.id(0)
        await dropConnection()
        transport.failNextConnects = 1
        await fireRetry()
        XCTAssertEqual(session.state, .reconnecting)
        var startsAtStop: Int?
        speaker.onStop = { [speech] in startsAtStop = speech?.starts }
        await fireRetry()
        XCTAssertEqual(startsAtStop, 1)
        XCTAssertEqual(session.state, .recording)
        XCTAssertEqual(speech.starts, 2)
        XCTAssertNil(retry.action)
        XCTAssertNil(window.action)
        XCTAssertEqual(call.reconnecting, [.init(id: id, value: true), .init(id: id, value: false)])
        XCTAssertTrue(session.isConversationActive)
        XCTAssertNil(session.error)
        XCTAssertTrue(transport.sent.isEmpty)
        // Receiving works again.
        try await startReply()
        XCTAssertEqual(player.begins, 1)
    }

    func testLogsDropAttemptsAndReconnectedOutcome() async {
        makeSession()
        await startActive()
        await dropConnection()
        transport.failNextConnects = 1
        clock.addTimeInterval(1)
        await fireRetry()
        clock.addTimeInterval(2)
        await fireRetry()
        XCTAssertEqual(notices.count, 4)
        XCTAssertEqual(notices[0], "Connection dropped during conversation: server close code 1006")
        XCTAssertTrue(notices[1].hasPrefix("Reconnect attempt 1 at 1.0 seconds: failed "), notices[1])
        XCTAssertEqual(notices[2], "Reconnect attempt 2 at 3.0 seconds: connected")
        XCTAssertEqual(notices[3], "Reconnect window ended: reconnected after 3.0 seconds")
        XCTAssertTrue(notices.allSatisfy { !$0.contains("hello") })
    }

    func testLogsGivingUpAfterSixtySeconds() async {
        makeSession()
        await startActive()
        await dropConnection()
        transport.failNextConnects = 100
        clock.addTimeInterval(1)
        await fireRetry()
        clock.addTimeInterval(59)
        window.fire()
        await settle()
        XCTAssertEqual(notices.count, 3)
        XCTAssertEqual(notices[0], "Connection dropped during conversation: server close code 1006")
        XCTAssertTrue(notices[1].hasPrefix("Reconnect attempt 1 at 1.0 seconds: failed "), notices[1])
        XCTAssertEqual(notices[2], "Reconnect window ended: gave up after 60.0 seconds")
    }

    func testLogsUserEndingTheWindow() async {
        makeSession()
        await startActive()
        await dropConnection()
        clock.addTimeInterval(7)
        session.endConversation()
        await settle()
        XCTAssertEqual(notices, [
            "Connection dropped during conversation: server close code 1006",
            "Reconnect window ended by the user after 7.0 seconds"
        ])
    }

    func testInterruptedTurnIsNotResentAfterReconnecting() async throws {
        makeSession()
        await startActive()
        try await bargeIn()
        await session.submitCapture()
        XCTAssertEqual(session.state, .waiting)
        try await waitUntil("heard sent") { self.transport.sent.count == 2 }
        let sent = transport.sent
        await dropConnection()
        XCTAssertEqual(session.state, .reconnecting)
        await fireRetry()
        XCTAssertEqual(session.state, .recording)
        XCTAssertEqual(transport.sent, sent)
    }

    func testWindowExpiryEndsTheConversationAndSpeaksConnectionLost() async {
        makeSession()
        await startActive()
        let id = call.id(0)
        await dropConnection()
        transport.failNextConnects = 100
        await fireRetry()
        window.fire()
        await settle()
        XCTAssertFalse(session.isConversationActive)
        XCTAssertEqual(session.state, .disconnected)
        XCTAssertEqual(session.error, .connectionLost)
        XCTAssertEqual(speaker.phrases, [.reconnecting, .connectionLost])
        XCTAssertNil(retry.action)
        XCTAssertEqual(call.reconnecting.last, .init(id: id, value: false))
        XCTAssertTrue(call.ends.isEmpty)
        XCTAssertEqual(window.seconds, 5)
        speaker.finishSpeaking()
        XCTAssertEqual(call.ends, [.init(id: id, failed: true)])
        // Exactly once, and it never listens or retries.
        window.fire()
        speaker.finishSpeaking()
        await settle()
        XCTAssertEqual(call.ends.count, 1)
        XCTAssertEqual(speech.starts, 1)
        XCTAssertEqual(transport.connects, 2)
        XCTAssertNil(retry.action)
    }

    func testConnectionLostPhraseLimitEndsTheCall() async {
        makeSession()
        await startActive()
        let id = call.id(0)
        await dropConnection()
        window.fire()
        await settle()
        XCTAssertTrue(call.ends.isEmpty)
        window.fire()
        await settle()
        XCTAssertEqual(call.ends, [.init(id: id, failed: true)])
        speaker.finishSpeaking()
        XCTAssertEqual(call.ends.count, 1)
    }

    func testWindowExpiryCutsOffAConnectThatNeverReturns() async {
        makeSession()
        await startActive()
        await dropConnection()
        transport.holdConnect = true
        await fireRetry()
        XCTAssertNotNil(transport.pendingConnect)
        let disconnects = transport.disconnects
        let schedules = retry.schedules
        window.fire()
        await settle()
        XCTAssertEqual(session.state, .disconnected)
        XCTAssertEqual(session.error, .connectionLost)
        XCTAssertFalse(session.isConversationActive)
        XCTAssertEqual(speaker.phrases.last, .connectionLost)
        XCTAssertEqual(transport.disconnects, disconnects + 1)
        // A late success is ignored and disconnected; nothing is scheduled or listened to.
        transport.pendingConnect?.resume()
        transport.pendingConnect = nil
        await settle()
        XCTAssertEqual(transport.disconnects, disconnects + 2)
        XCTAssertEqual(session.state, .disconnected)
        XCTAssertEqual(session.error, .connectionLost)
        XCTAssertEqual(retry.schedules, schedules)
        XCTAssertNil(retry.action)
        XCTAssertEqual(speech.starts, 1)
        XCTAssertEqual(call.reconnecting.last?.value, false)
    }

    func testEndConversationDuringReconnectingIsSilentAndImmediate() async {
        makeSession()
        await startActive()
        let id = call.id(0)
        await dropConnection()
        transport.holdConnect = true
        await fireRetry()
        let stops = speaker.stops
        session.endConversation()
        XCTAssertEqual(session.state, .disconnected)
        XCTAssertNil(session.error)
        XCTAssertFalse(session.isConversationActive)
        XCTAssertEqual(call.ends, [.init(id: id, failed: false)])
        XCTAssertGreaterThan(speaker.stops, stops)
        XCTAssertEqual(speaker.phrases, [.reconnecting])
        XCTAssertNil(retry.action)
        XCTAssertNil(window.action)
        let connects = transport.connects
        transport.pendingConnect?.resume()
        transport.pendingConnect = nil
        await settle()
        XCTAssertEqual(transport.connects, connects)
        XCTAssertEqual(session.state, .disconnected)
        XCTAssertNil(session.error)
        XCTAssertEqual(speech.starts, 1)
    }

    func testCallEndedByIOSDuringReconnectingStopsRetrying() async {
        makeSession()
        await startActive()
        await dropConnection()
        call.endFromSystem()
        await settle()
        XCTAssertEqual(session.state, .disconnected)
        XCTAssertNil(session.error)
        XCTAssertFalse(session.isConversationActive)
        XCTAssertTrue(call.ends.isEmpty)
        XCTAssertEqual(speaker.phrases, [.reconnecting])
        XCTAssertGreaterThan(speaker.stops, 0)
        XCTAssertNil(retry.action)
        XCTAssertNil(window.action)
    }

    func testMuteDuringReconnectingOnlyUpdatesMuteAndHoldsAfterwards() async {
        makeSession()
        await startActive()
        await dropConnection()
        call.setMuted(true)
        await settle()
        XCTAssertTrue(session.isMuted)
        XCTAssertEqual(session.state, .reconnecting)
        XCTAssertEqual(speech.starts, 1)
        call.setMuted(false)
        await settle()
        XCTAssertFalse(session.isMuted)
        XCTAssertEqual(speech.starts, 1)
        call.setMuted(true)
        await fireRetry()
        XCTAssertEqual(session.state, .ready)
        XCTAssertTrue(session.isMuted)
        XCTAssertEqual(speech.starts, 1)
        XCTAssertEqual(session.statusText, "Muted")
        XCTAssertEqual(call.reconnecting.last?.value, false)
    }
}

// MARK: Connect timeout

extension SessionControllerTests {
    private func holdFirstConnect() -> XCTestExpectation {
        session.serverURL = "ws://localhost:8080/conversation"
        transport.holdConnect = true
        let held = expectation(description: "connect held")
        transport.onConnectHeld = { held.fulfill() }
        return held
    }

    private func assertTimedOut() {
        XCTAssertEqual(session.state, .disconnected)
        XCTAssertEqual(session.error, .couldNotConnect)
        XCTAssertEqual(transport.disconnects, 1)
        XCTAssertTrue(call.starts.isEmpty)
        XCTAssertEqual(transport.connects, 1)
    }

    func testConnectTimeoutConstant() {
        XCTAssertEqual(SessionController.connectTimeoutSeconds, 15)
    }

    func testStartTimesOutWhenConnectNeverAnswers() async throws {
        makeSession()
        let held = holdFirstConnect()
        let start = try await acceptedStart()
        await fulfillment(of: [held], timeout: 2)
        XCTAssertEqual(connectTimer.seconds, 15)
        connectTimer.fire()
        try await waitUntil("timed out") { self.session.state == .disconnected }
        assertTimedOut()
        transport.pendingConnect?.resume()
        transport.pendingConnect = nil
        await start.value
        XCTAssertEqual(session.state, .disconnected)
        XCTAssertEqual(session.error, .couldNotConnect)
    }

    func testConnectTimesOutWhenConnectNeverAnswers() async throws {
        makeSession()
        let held = holdFirstConnect()
        let connecting = AsyncTestGate.Operation { await self.session.connect() }
        defer { connecting.cancel() }
        await fulfillment(of: [held], timeout: 2)
        XCTAssertEqual(connectTimer.seconds, 15)
        connectTimer.fire()
        try await waitUntil("timed out") { self.session.state == .disconnected }
        assertTimedOut()
        transport.pendingConnect?.resume()
        transport.pendingConnect = nil
        try await connecting.join(named: "timed out connect returned")
        XCTAssertEqual(session.state, .disconnected)
    }

    func testSuccessfulConnectCancelsTimeoutAndStaleActionDoesNothing() async throws {
        makeSession()
        let held = holdFirstConnect()
        let connecting = AsyncTestGate.Operation { await self.session.connect() }
        defer { connecting.cancel() }
        await fulfillment(of: [held], timeout: 2)
        let stale = try XCTUnwrap(connectTimer.action)
        transport.pendingConnect?.resume()
        transport.pendingConnect = nil
        try await connecting.join(named: "connect returned")
        XCTAssertEqual(session.state, .ready)
        XCTAssertNil(connectTimer.action)
        stale()
        for _ in 0..<40 { await Task.yield() }
        XCTAssertEqual(session.state, .ready)
        XCTAssertNil(session.error)
        XCTAssertEqual(transport.disconnects, 0)
    }

    func testFailedConnectCancelsTimeoutAndStaleActionDoesNothing() async throws {
        makeSession()
        session.serverURL = "ws://localhost:8080/conversation"
        transport.holdConnect = true
        let held = expectation(description: "connect held")
        transport.onConnectHeld = { held.fulfill() }
        let connecting = AsyncTestGate.Operation { await self.session.connect() }
        defer { connecting.cancel() }
        await fulfillment(of: [held], timeout: 2)
        let stale = try XCTUnwrap(connectTimer.action)
        transport.holdConnect = false
        transport.pendingConnect?.resume()
        transport.pendingConnect = nil
        try await connecting.join(named: "connect returned")
        // A throwing connect is exercised directly below.
        session.disconnect()
        transport.connectError = TestError.failed
        await session.connect()
        XCTAssertEqual(session.error, .couldNotConnect)
        XCTAssertNil(connectTimer.action)
        let disconnects = transport.disconnects
        stale()
        for _ in 0..<40 { await Task.yield() }
        XCTAssertEqual(session.error, .couldNotConnect)
        XCTAssertEqual(session.state, .disconnected)
        XCTAssertEqual(transport.disconnects, disconnects)
    }
}

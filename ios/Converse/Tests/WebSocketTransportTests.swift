#if os(macOS)
import CryptoKit
import Network
import XCTest
@testable import ConverseCore

@MainActor
final class WebSocketTransportTests: XCTestCase {
    func testRemoteCloseWithoutReceiveDiscardsRecording() async throws {
        let server = LocalWebSocketServer(mode: .close)
        let url = try await server.start()
        defer { server.stop() }
        let transport = WebSocketTransport()
        let speech = TransportTestSpeech()
        let timer = TransportTestTimer()
        let name = "ConverseTransportTests.\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let controller = SessionController(defaults: defaults, transport: transport,
                                           recognition: speech, timer: timer, silenceTimer: TransportTestTimer(),
                                           player: TransportTestPlayer(), call: FakeCall(),
                                           retryTimer: DeadlineTimer(), windowTimer: DeadlineTimer(), connectTimer: DeadlineTimer(),
                                           speaker: FakeSpeaker(), tones: FakeTones())
        controller.serverURL = url.absoluteString
        await controller.connect()
        XCTAssertEqual(controller.state, .ready)
        await controller.startCapture()
        XCTAssertEqual(controller.state, .recording)
        let disconnected = expectation(description: "Remote close stops capture without receive")
        let productionCallback = try XCTUnwrap(transport.onDisconnect)
        transport.onDisconnect = { reason in productionCallback(reason); disconnected.fulfill() }
        await fulfillment(of: [disconnected], timeout: 3)
        XCTAssertEqual(controller.state, .disconnected)
        XCTAssertEqual(controller.error?.phoneText, "The connection to the server failed. Connect again to start a new conversation.")
        XCTAssertEqual(speech.cancels, 1)
        XCTAssertTrue(timer.cancelled)
        await controller.submitCapture()
        XCTAssertEqual(speech.finishes, 0)
    }

    func testRawFramesArePreservedAndPendingReceiveIsCancelledOnDisconnect() async throws {
        let server = LocalWebSocketServer(mode: .message)
        let url = try await server.start()
        defer { server.stop() }
        let transport = WebSocketTransport()
        defer { transport.disconnect() }
        try await transport.connect(to: url)
        try await Task.sleep(nanoseconds: 100_000_000)
        let message = try await transport.receive()
        guard case .string(let text) = message else { return XCTFail("Expected unchanged text frame") }
        XCTAssertEqual(text, "held frame")
        let receiving = Task { try await transport.receive() }
        await Task.yield()
        transport.disconnect()
        do {
            _ = try await receiving.value
            XCTFail("Disconnect must end the pending receive")
        } catch {
            // Depending on scheduling, disconnect can precede the receive call.
            XCTAssertTrue(error is CancellationError || error is URLError)
        }
        try await transport.connect(to: url)
        let next = try await transport.receive()
        guard case .string(let nextText) = next else { return XCTFail("Expected new connection's text") }
        XCTAssertEqual(nextText, "held frame")
    }

    func testUnreadRawFrameLimitDisconnectsInsteadOfGrowingWithoutBound() async throws {
        let server = LocalWebSocketServer(mode: .flood)
        let url = try await server.start()
        defer { server.stop() }
        let transport = WebSocketTransport()
        defer { transport.disconnect() }
        let disconnected = expectation(description: "Unread frame queue is bounded")
        transport.onDisconnect = { _ in disconnected.fulfill() }
        try await transport.connect(to: url)
        await fulfillment(of: [disconnected], timeout: 3)
    }

    func testBufferOverflowReportsReceiveBufferFull() async throws {
        let server = LocalWebSocketServer(mode: .flood)
        let url = try await server.start()
        defer { server.stop() }
        let transport = WebSocketTransport()
        defer { transport.disconnect() }
        var reported: DisconnectReason?
        let disconnected = expectation(description: "Overflow reports its reason")
        transport.onDisconnect = { reported = $0; disconnected.fulfill() }
        try await transport.connect(to: url)
        await fulfillment(of: [disconnected], timeout: 3)
        XCTAssertEqual(reported, .receiveBufferFull)
    }

    func testUnreadByteCapDisconnectsBelowFrameCountCap() async throws {
        let server = LocalWebSocketServer(mode: .byteFlood)
        let url = try await server.start()
        defer { server.stop() }
        let transport = WebSocketTransport()
        defer { transport.disconnect() }
        let disconnected = expectation(description: "Unread byte cap is bounded independently of frame count")
        transport.onDisconnect = { _ in disconnected.fulfill() }
        try await transport.connect(to: url)
        // 513 valid-size frames exceed 16 MiB, but not the 1024-frame cap.
        // Holding the consumer models slow playback without a wall-clock sleep.
        await fulfillment(of: [disconnected], timeout: 10)
        do { _ = try await transport.receive(); XCTFail("Overflow must discard queued frames") } catch {}
    }

    func testReceiveAndHeartbeatContinueWhilePlaybackCompletionIsGated() async throws {
        let ping = expectation(description: "Peer receives heartbeat while audio is held")
        let server = LocalWebSocketServer(mode: .reply)
        let url = try await server.start()
        defer { server.stop() }
        let pingTimer = ManualTimer()
        let transport = WebSocketTransport(pingTimer: pingTimer, livenessTimer: ManualTimer())
        let player = GatedTransportPlayer()
        let eof = expectation(description: "Done received before playback completion")
        player.onEOF = { eof.fulfill() }
        let speech = TransportTestSpeech()
        let name = "ConverseTransportTests.\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let controller = SessionController(defaults: defaults, transport: transport, recognition: speech,
            timer: TransportTestTimer(), silenceTimer: TransportTestTimer(), player: player, call: FakeCall(),
                                           retryTimer: DeadlineTimer(), windowTimer: DeadlineTimer(), connectTimer: DeadlineTimer(),
                                           speaker: FakeSpeaker(), tones: FakeTones())
        defer { controller.disconnect() }
        speech.isReplyPlaying = { controller.state == .playing }
        controller.serverURL = url.absoluteString
        await controller.connect()
        await controller.startConversation()
        await controller.submitCapture()
        await fulfillment(of: [eof], timeout: 5)
        server.observeNextPing { ping.fulfill() }
        pingTimer.fire()
        await fulfillment(of: [ping], timeout: 5)
        XCTAssertEqual(controller.state, .playing)
        XCTAssertEqual(speech.starts, 1)
        XCTAssertEqual(player.buffers, [Data([1, 2]), Data([3, 4])])
        XCTAssertNotNil(player.pending)
        player.complete()
        for _ in 0..<500 where controller.state != .recording { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(speech.starts, 1, "The overlap capture becomes the next turn without a restart")
        XCTAssertEqual(controller.state, .recording)
    }

    func testTimingConstants() {
        XCTAssertEqual(WebSocketTransport.pingIntervalSeconds, 2)
        XCTAssertEqual(WebSocketTransport.livenessTimeoutSeconds, 20)
    }

    func testSilenceTimesOutWithHeartbeatTimeout() async throws {
        let server = LocalWebSocketServer(mode: .silent)
        let url = try await server.start()
        defer { server.stop() }
        let liveness = ManualTimer()
        let transport = WebSocketTransport(pingTimer: ManualTimer(), livenessTimer: liveness)
        defer { transport.disconnect() }
        var reported: DisconnectReason?
        transport.onDisconnect = { reported = $0 }
        try await transport.connect(to: url)
        XCTAssertEqual(liveness.seconds, 20)
        liveness.fire()
        XCTAssertEqual(reported, .heartbeatTimeout)
    }

    func testEveryReceivedFrameResetsLivenessAndRegularFramesKeepSocketOpen() async throws {
        let server = LocalWebSocketServer(mode: .pong)
        let url = try await server.start()
        defer { server.stop() }
        let liveness = ManualTimer()
        let transport = WebSocketTransport(pingTimer: ManualTimer(), livenessTimer: liveness)
        defer { transport.disconnect() }
        var reported: DisconnectReason?
        transport.onDisconnect = { reported = $0 }
        try await transport.connect(to: url)
        // Each frame reschedules (and so resets) the 20 s deadline. CaptureTimer.schedule replaces the previous deadline, so frames less than 20 s apart never let it fire.
        for _ in 0..<6 {
            let before = liveness.scheduleCount
            server.sendText("frame")
            _ = try await transport.receive()
            XCTAssertEqual(liveness.scheduleCount, before + 1)
            XCTAssertEqual(liveness.seconds, 20)
            XCTAssertNil(reported)
        }
        liveness.fire()
        XCTAssertEqual(reported, .heartbeatTimeout)
    }

    func testPongResetsLiveness() async throws {
        let server = LocalWebSocketServer(mode: .pong)
        let url = try await server.start()
        defer { server.stop() }
        let ping = ManualTimer()
        let liveness = ManualTimer()
        let transport = WebSocketTransport(pingTimer: ping, livenessTimer: liveness)
        defer { transport.disconnect() }
        try await transport.connect(to: url)
        XCTAssertEqual(ping.seconds, 2)
        let before = liveness.scheduleCount
        ping.fire()
        XCTAssertEqual(ping.seconds, 2, "Ping reschedules itself")
        for _ in 0..<500 where liveness.scheduleCount == before { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(liveness.scheduleCount, before + 1)
        XCTAssertEqual(liveness.seconds, 20)
    }

    func testOldLivenessTimerCannotDisconnectReconnectedSocket() async throws {
        let silent = LocalWebSocketServer(mode: .silent)
        let healthy = LocalWebSocketServer(mode: .pong)
        let oldURL = try await silent.start()
        let newURL = try await healthy.start()
        defer { silent.stop(); healthy.stop() }
        let liveness = ManualTimer()
        let transport = WebSocketTransport(pingTimer: ManualTimer(), livenessTimer: liveness)
        defer { transport.disconnect() }
        var reported: DisconnectReason?
        transport.onDisconnect = { reported = $0 }
        try await transport.connect(to: oldURL)
        let stale = try XCTUnwrap(liveness.action)
        transport.disconnect()
        try await transport.connect(to: newURL)
        stale()
        XCTAssertNil(reported)
    }

    func testExplicitDisconnectCancelsTimers() async throws {
        let server = LocalWebSocketServer(mode: .silent)
        let url = try await server.start()
        defer { server.stop() }
        let ping = ManualTimer()
        let liveness = ManualTimer()
        let transport = WebSocketTransport(pingTimer: ping, livenessTimer: liveness)
        try await transport.connect(to: url)
        transport.disconnect()
        XCTAssertTrue(ping.cancelled)
        XCTAssertTrue(liveness.cancelled)
    }
}

@MainActor
private final class ManualTimer: CaptureTimer {
    var action: (() -> Void)?
    var seconds: TimeInterval?
    var scheduleCount = 0
    var cancelled = false
    func schedule(after seconds: TimeInterval, action: @escaping () -> Void) {
        self.seconds = seconds
        self.action = action
        scheduleCount += 1
        cancelled = false
    }
    func cancel() { cancelled = true; action = nil }
    func fire() { action?() }
}

// A loopback-only WebSocket peer for control frames and fixed synthetic replies.
// No external process, model, audio hardware or development server is needed.
private final class LocalWebSocketServer: @unchecked Sendable {
    enum Mode { case close, silent, pong, message, flood, byteFlood, reply }
    private let mode: Mode
    private let queue = DispatchQueue(label: "ConverseTests.websocket")
    private var listener: NWListener?
    private var startResolved = false
    private var connections: [NWConnection] = []

    private var onPing: (() -> Void)?
    init(mode: Mode) { self.mode = mode }

    func observeNextPing(_ callback: @escaping () -> Void) {
        queue.async { self.onPing = callback }
    }

    func start() async throws -> URL {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        self.listener = listener
        return try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [weak self] state in
                guard let self, !self.startResolved else { return }
                switch state {
                case .ready:
                    self.startResolved = true
                    continuation.resume(returning: URL(string: "ws://127.0.0.1:\(self.listener!.port!.rawValue)/conversation")!)
                case .failed(let error):
                    self.startResolved = true
                    continuation.resume(throwing: error)
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else { return }
                self.connections.append(connection)
                connection.start(queue: self.queue)
                self.handshake(connection, buffered: Data())
            }
            listener.start(queue: queue)
        }
    }

    func sendText(_ text: String) {
        queue.async {
            let payload = Array(text.utf8)
            for connection in self.connections {
                connection.send(content: Data([0x81, UInt8(payload.count)] + payload), completion: .contentProcessed { _ in })
            }
        }
    }

    func play(pcm: Data) async throws {}
    func stop() {
        queue.sync {
            listener?.cancel()
            listener?.stateUpdateHandler = nil
            listener?.newConnectionHandler = nil
            connections.forEach { $0.cancel() }
            connections.removeAll()
        }
    }

    private func handshake(_ connection: NWConnection, buffered: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, ended, error in
            guard let self, error == nil, !ended, let data else { return }
            let bytes = buffered + data
            guard let request = String(data: bytes, encoding: .utf8), request.contains("\r\n\r\n") else {
                self.handshake(connection, buffered: bytes)
                return
            }
            guard let line = request.components(separatedBy: "\r\n").first(where: {
                $0.lowercased().hasPrefix("sec-websocket-key:")
            }) else { return }
            let key = line.split(separator: ":", maxSplits: 1)[1].trimmingCharacters(in: .whitespaces)
            let digest = Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))
            let accept = Data(digest).base64EncodedString()
            let response = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n"
            connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in })
            if self.mode == .close {
                self.queue.asyncAfter(deadline: .now() + 0.15) {
                    connection.send(content: Data([0x88, 0x02, 0x03, 0xe8]), completion: .contentProcessed { _ in })
                }
            } else {
                if self.mode == .message {
                    let text = Array("held frame".utf8)
                    connection.send(content: Data([0x81, UInt8(text.count)] + text), completion: .contentProcessed { _ in })
                } else if self.mode == .flood {
                    let frames = Data(Array(repeating: [UInt8(0x81), 0], count: 1025).flatMap { $0 })
                    connection.send(content: frames, completion: .contentProcessed { _ in })
                } else if self.mode == .byteFlood {
                    var frames = Data()
                    let frame = Data([0x81, 126, 128, 0]) + Data(repeating: 120, count: 32_768)
                    for _ in 0..<513 { frames.append(frame) }
                    connection.send(content: frames, completion: .contentProcessed { _ in })
                }
                self.controlFrames(connection, buffered: Data())
            }
        }
    }

    private func controlFrames(_ connection: NWConnection, buffered: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, ended, error in
            guard let self, error == nil, !ended, let data else { return }
            var bytes = [UInt8](buffered + data)
            while bytes.count >= 2 {
                let length = Int(bytes[1] & 0x7f)
                let masked = bytes[1] & 0x80 != 0
                let header = masked ? 6 : 2
                guard length <= 125, bytes.count >= header + length else { break }
                var payload = Array(bytes[header..<(header + length)])
                if masked {
                    for index in payload.indices { payload[index] ^= bytes[2 + index % 4] }
                }
                // Only a new turn gets a reply; `user.heard` is also a text frame.
                if bytes[0] & 0x0f == 1, self.mode == .reply,
                   String(decoding: payload, as: UTF8.self).contains("user.text") {
                    let messages = [
                        #"{"type":"agent.sentence","index":0,"text":"x"}"#,
                        #"{"type":"agent.audio","sequence":0,"sentence":0,"data":"AQI="}"#,
                        #"{"type":"agent.audio","sequence":1,"sentence":0,"data":"AwQ="}"#,
                        #"{"type":"agent.done","sentences":1,"chunks":2}"#
                    ]
                    for message in messages {
                        let payload = Array(message.utf8)
                        connection.send(content: Data([0x81, UInt8(payload.count)] + payload), completion: .contentProcessed { _ in })
                    }
                }
                if bytes[0] & 0x0f == 9, self.mode != .silent {
                    let callback = self.onPing
                    self.onPing = nil
                    callback?()
                    connection.send(content: Data([0x8a, UInt8(length)] + payload), completion: .contentProcessed { _ in })
                }
                bytes.removeFirst(header + length)
            }
            self.controlFrames(connection, buffered: Data(bytes))
        }
    }
}

@MainActor
private final class TransportTestSpeech: SpeechCapture {
    var cancels = 0
    var finishes = 0
    var starts = 0
    var overlapStarts = 0
    var isReplyPlaying: () -> Bool = { false }
    var onStart: (() -> Void)?
    func start(onSpeech: @escaping () -> Void, onVoiceActivity: @escaping () -> Void, onFailure: @escaping () -> Void) async throws {
        if isReplyPlaying() { overlapStarts += 1 } else { starts += 1 }
        onStart?()
    }
    func finish() async throws -> String { finishes += 1; return "must not send" }
    func cancel() { cancels += 1 }
}

@MainActor
private final class TransportTestTimer: CaptureTimer {
    var cancelled = false
    func schedule(after seconds: TimeInterval, action: @escaping () -> Void) { cancelled = false }
    func cancel() { cancelled = true }
}

@MainActor
private final class TransportTestPlayer: ConversationPlayer {
    func open() throws {}
    func close() {}
    func beginStream(onStarted: @escaping () -> Void, onFailure: @escaping () -> Void,
                     onRouteChange: @escaping () -> Void) throws {}
    func enqueue(pcm: Data, sentence: Int) throws {}
    var sentencesStarted: Int { 0 }
    func endStream() async throws {}
    func stop() {}
}

@MainActor
private final class GatedTransportPlayer: ConversationPlayer {
    func open() throws {}
    func close() {}
    var buffers: [Data] = []
    var pending: CheckedContinuation<Void, Error>?
    var onEOF: (() -> Void)?
    private var onStarted: (() -> Void)?
    private(set) var sentencesStarted = 0
    func beginStream(onStarted: @escaping () -> Void, onFailure: @escaping () -> Void,
                     onRouteChange: @escaping () -> Void) throws {
        self.onStarted = onStarted
        sentencesStarted = 0
    }
    func enqueue(pcm: Data, sentence: Int) throws {
        sentencesStarted = max(sentencesStarted, sentence + 1)
        buffers.append(pcm)
        onStarted?()
        onStarted = nil
    }
    func endStream() async throws {
        try await withCheckedThrowingContinuation {
            pending = $0
            onEOF?()
        }
    }
    func complete() {
        let continuation = pending
        pending = nil
        continuation?.resume()
    }
    func stop() {
        let continuation = pending
        pending = nil
        continuation?.resume(throwing: CancellationError())
    }
}
#endif

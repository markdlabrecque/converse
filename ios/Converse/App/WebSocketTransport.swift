import ConverseCore
import Foundation

@MainActor
final class WebSocketTransport: NSObject, ConversationTransport, URLSessionWebSocketDelegate {
    var onDisconnect: ((DisconnectReason) -> Void)?
    private var session: URLSession?
    private var socket: URLSessionWebSocketTask?
    private var opening: CheckedContinuation<Void, Error>?
    private var reader: Task<Void, Never>?
    private var incoming: [URLSessionWebSocketTask.Message] = []
    private var incomingBytes = 0
    private var receiving: CheckedContinuation<URLSessionWebSocketTask.Message, Error>?
    private let pingTimer: CaptureTimer
    private let livenessTimer: CaptureTimer

    static let pingIntervalSeconds: TimeInterval = 2
    static let livenessTimeoutSeconds: TimeInterval = 20

    init(pingTimer: CaptureTimer? = nil, livenessTimer: CaptureTimer? = nil) {
        self.pingTimer = pingTimer ?? DeadlineTimer()
        self.livenessTimer = livenessTimer ?? DeadlineTimer()
        super.init()
    }

    func connect(to url: URL) async throws {
        disconnect()
        let session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
        self.session = session
        let socket = session.webSocketTask(with: url)
        socket.maximumMessageSize = 32768
        self.socket = socket
        try await withCheckedThrowingContinuation { continuation in
            opening = continuation
            socket.resume()
        }
    }

    func send(text: String) async throws {
        guard let socket else { throw URLError(.notConnectedToInternet) }
        try await socket.send(.string(text))
    }

    func disconnect() {
        pingTimer.cancel()
        livenessTimer.cancel()
        reader?.cancel()
        reader = nil
        incoming.removeAll()
        incomingBytes = 0
        let receiver = receiving
        receiving = nil
        receiver?.resume(throwing: CancellationError())
        let continuation = opening
        opening = nil
        let oldSocket = socket
        socket = nil
        oldSocket?.cancel(with: .goingAway, reason: nil)
        session?.invalidateAndCancel()
        session = nil
        continuation?.resume(throwing: CancellationError())
    }

    // The controller consumes one application frame at a time and validates the protocol.
    func receive() async throws -> URLSessionWebSocketTask.Message {
        guard socket != nil else { throw URLError(.notConnectedToInternet) }
        if !incoming.isEmpty {
            let message = incoming.removeFirst()
            incomingBytes -= byteCount(message)
            return message
        }
        guard receiving == nil else { throw URLError(.resourceUnavailable) }
        return try await withCheckedThrowingContinuation { receiving = $0 }
    }

    private func byteCount(_ message: URLSessionWebSocketTask.Message) -> Int {
        switch message {
        case .string(let text): return text.utf8.count
        case .data(let data): return data.count
        @unknown default: return 32768
        }
    }

    // URLSession processes close/pong frames reliably only with a read pending.
    // Preserve raw application frames for the controller; do not parse them.
    private func readFrames(_ socket: URLSessionWebSocketTask) {
        reader = Task { @MainActor [weak self] in
            do {
                while !Task.isCancelled {
                    let message = try await socket.receive()
                    guard !Task.isCancelled, let self, self.socket === socket else { return }
                    self.markAlive(socket)
                    if let receiver = self.receiving {
                        self.receiving = nil
                        receiver.resume(returning: message)
                    } else {
                        let size = self.byteCount(message)
                        // Bound unread raw frames, including base64 overhead for
                        // the contract's 8 MiB PCM limit. No transcripts persist.
                        guard self.incoming.count < 1024,
                              self.incomingBytes + size <= 16 * 1024 * 1024 else {
                            self.closed(socket, reason: .receiveBufferFull)
                            return
                        }
                        self.incoming.append(message)
                        self.incomingBytes += size
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                self?.closed(socket, reason: Self.reason(for: error))
            }
        }
    }

    nonisolated func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                                didOpenWithProtocol protocol: String?) {
        Task { @MainActor in
            guard self.socket === webSocketTask else { return }
            let continuation = self.opening
            self.opening = nil
            self.readFrames(webSocketTask)
            self.monitor(webSocketTask)
            continuation?.resume()
        }
    }

    nonisolated func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                                didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        Task { @MainActor in self.closed(webSocketTask, reason: .closeCode(closeCode.rawValue)) }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask,
                                didCompleteWithError error: Error?) {
        let reason = Self.reason(for: error)
        Task { @MainActor in self.closed(task, reason: reason) }
    }

    // Detect a peer that stops sending anything, even if TCP never reports a close.
    // Any received frame or pong counts as liveness; pings only prompt a pong.
    private func monitor(_ socket: URLSessionWebSocketTask) {
        markAlive(socket)
        schedulePing(socket)
    }

    private func markAlive(_ socket: URLSessionWebSocketTask) {
        guard self.socket === socket else { return }
        livenessTimer.schedule(after: Self.livenessTimeoutSeconds) { [weak self] in
            guard let self, self.socket === socket else { return }
            self.closed(socket, reason: .heartbeatTimeout)
        }
    }

    private func schedulePing(_ socket: URLSessionWebSocketTask) {
        pingTimer.schedule(after: Self.pingIntervalSeconds) { [weak self] in
            guard let self, self.socket === socket else { return }
            // URLSession need not invoke this handler when the socket is
            // cancelled. Do not suspend a continuation waiting for it.
            socket.sendPing { [weak self] error in
                Task { @MainActor in
                    guard let self, self.socket === socket else { return }
                    if let error {
                        self.closed(socket, reason: Self.reason(for: error))
                    } else {
                        self.markAlive(socket)
                    }
                }
            }
            self.schedulePing(socket)
        }
    }

    nonisolated static func reason(for error: Error?) -> DisconnectReason {
        guard let error = error as NSError? else { return .networkError(domain: "none", code: 0) }
        return .networkError(domain: error.domain, code: error.code)
    }

    private func closed(_ task: URLSessionTask, reason: DisconnectReason) {
        guard socket === task else { return }
        disconnect()
        onDisconnect?(reason)
    }
}

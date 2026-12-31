import NIOCore

/// A turn's deadline: it fires after `silent` without upstream activity, and never later than
/// `max` after the turn started. Bound to one event loop; call every method on it.
final class TurnDeadline {
    private let eventLoop: EventLoop
    private let silent: TimeAmount
    private let max: TimeAmount
    private let onExpire: () -> Void
    private var started: NIODeadline?
    private var scheduled: Scheduled<Void>?

    init(eventLoop: EventLoop, silent: TimeAmount, max: TimeAmount, onExpire: @escaping () -> Void) {
        self.eventLoop = eventLoop
        self.silent = silent
        self.max = max
        self.onExpire = onExpire
    }

    func start() {
        eventLoop.preconditionInEventLoop()
        started = eventLoop.now
        schedule()
    }

    /// Upstream sent a status or reply text: the silent wait starts again.
    func activity() {
        eventLoop.preconditionInEventLoop()
        guard started != nil else { return }
        schedule()
    }

    func stop() {
        eventLoop.preconditionInEventLoop()
        started = nil
        scheduled?.cancel()
        scheduled = nil
    }

    private func schedule() {
        guard let started else { return }
        scheduled?.cancel()
        let at = Swift.min(eventLoop.now + silent, started + max)
        scheduled = eventLoop.scheduleTask(deadline: at) { [weak self] in
            guard let self, self.started != nil else { return }
            self.stop()
            self.onExpire()
        }
    }
}
